//! In-memory multiplexer state machine: sessions -> windows -> split trees -> blocks.

use std::{
    collections::HashMap,
    path::PathBuf,
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering},
    },
};

use base64::{Engine as _, engine::general_purpose::STANDARD as BASE64};
use nd7_proto::{
    control::{ErrorCode, EventFrame, RpcError},
    id::{BlockId, SessionId, SplitId, WindowId, validate_label},
    layout::{BlockView, FocusDirection, LayoutNode, SessionSummary, SessionView, WindowView},
    methods::{
        BlockCaptureParams, BlockCaptureResult, BlockCloseResult, BlockInputParams,
        BlockInputResult, BlockRespawnParams, BlockSetLabelParams, InputPart, PrincipalInfo,
        SessionCloseWindowResult, SessionCreateParams, SessionCreateResult, SessionListResult,
        SessionNewSplitParams, SessionNewSplitResult, SessionNewWindowParams,
        SessionNewWindowResult, SessionResizePaneParams, SessionSetLabelParams,
        SessionSwapBlocksParams, SessionZoomBlockParams,
    },
};
use rand_core::{OsRng, RngCore};
use serde_json::json;
use tokio::sync::{broadcast, watch};

use crate::{
    peer::ProcessIdentity,
    pty::{BlockRuntime, DEFAULT_COLS, DEFAULT_ROWS, ExitState, SpawnSpec},
    tree,
};

/// Resource limits (F1 defaults).
pub const MAX_SESSIONS: usize = 64;
pub const MAX_WINDOWS_PER_SESSION: usize = 64;
pub const MAX_BLOCKS_PER_WINDOW: usize = 64;

const EVENT_CHANNEL_CAP: usize = 1024;

/// Authenticated caller principal.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Principal {
    Owner,
    Block(BlockId),
}

impl Principal {
    pub fn to_info(self) -> PrincipalInfo {
        match self {
            Principal::Owner => PrincipalInfo::Owner,
            Principal::Block(block_id) => PrincipalInfo::Block { block_id },
        }
    }
}

struct BlockEntry {
    id: BlockId,
    label: Option<String>,
    creator: Option<BlockId>,
    /// 256-bit cryptographically random hex token; kept in memory only, never serialized.
    token: String,
    runtime: Arc<BlockRuntime>,
}

impl BlockEntry {
    fn view(&self) -> BlockView {
        let (cols, rows) = self.runtime.dims();
        let exit = self.runtime.exit_state();
        BlockView {
            id: self.id,
            label: self.label.clone(),
            cwd: self.runtime.cwd.to_string_lossy().into_owned(),
            argv: self.runtime.argv.clone(),
            pid: Some(self.runtime.pid()),
            alive: !exit.exited,
            exit_code: exit.exit_code,
            sandboxed: self.runtime.sandboxed,
            cols,
            rows,
            title: self.runtime.title(),
            creator: self.creator,
        }
    }
}

struct WindowEntry {
    id: WindowId,
    label: Option<String>,
    layout: LayoutNode,
    focused_block: BlockId,
    zoomed_block: Option<BlockId>,
    blocks: HashMap<BlockId, BlockEntry>,
}

impl WindowEntry {
    fn view(&self, index: usize) -> WindowView {
        let ordered_ids = tree::leaf_ids(&self.layout);
        let blocks = ordered_ids
            .into_iter()
            .filter_map(|id| self.blocks.get(&id).map(BlockEntry::view))
            .collect();
        WindowView {
            id: self.id,
            label: self.label.clone(),
            index,
            layout: self.layout.clone(),
            focused_block: self.focused_block,
            zoomed_block: self.zoomed_block,
            blocks,
        }
    }
}

struct SessionEntry {
    id: SessionId,
    label: Option<String>,
    revision: u64,
    active_window: WindowId,
    windows: Vec<WindowEntry>,
}

impl SessionEntry {
    fn view(&self) -> SessionView {
        let windows = self
            .windows
            .iter()
            .enumerate()
            .map(|(i, w)| w.view(i))
            .collect();
        SessionView {
            id: self.id,
            label: self.label.clone(),
            revision: self.revision,
            active_window: self.active_window,
            windows,
        }
    }

    fn summary(&self) -> SessionSummary {
        let block_count = self.windows.iter().map(|w| w.blocks.len()).sum();
        SessionSummary {
            id: self.id,
            label: self.label.clone(),
            revision: self.revision,
            window_count: self.windows.len(),
            block_count,
        }
    }
}

/// Shared daemon state synchronized across control and data connections.
pub struct ServerState {
    pub home: PathBuf,
    pub owner_sock: PathBuf,
    pub block_sock: PathBuf,
    pub nd7_bin: PathBuf,
    inner: Mutex<InnerState>,
    next_seq: AtomicU64,
    event_tx: broadcast::Sender<EventFrame>,
    shutdown_tx: watch::Sender<bool>,
}

#[derive(Default)]
struct InnerState {
    sessions: Vec<SessionEntry>,
    /// Fast token -> (BlockId, ProcessIdentity) lookup for `nd7d.sock` authentication.
    tokens: HashMap<String, (BlockId, ProcessIdentity)>,
}

struct SpawnOpts {
    block_id: BlockId,
    argv: Option<Vec<String>>,
    cwd: Option<String>,
    cols: Option<u16>,
    rows: Option<u16>,
    no_sandbox: bool,
    token: String,
}

impl ServerState {
    pub fn new(
        home: PathBuf,
        owner_sock: PathBuf,
        block_sock: PathBuf,
        nd7_bin: PathBuf,
    ) -> Arc<Self> {
        let (event_tx, _) = broadcast::channel(EVENT_CHANNEL_CAP);
        let (shutdown_tx, _) = watch::channel(false);
        Arc::new(Self {
            home,
            owner_sock,
            block_sock,
            nd7_bin,
            inner: Mutex::new(InnerState::default()),
            next_seq: AtomicU64::new(1),
            event_tx,
            shutdown_tx,
        })
    }

    pub fn shutdown_receiver(&self) -> watch::Receiver<bool> {
        self.shutdown_tx.subscribe()
    }

    pub fn trigger_shutdown(&self) {
        let _ = self.shutdown_tx.send(true);
    }

    pub fn current_seq(&self) -> u64 {
        self.next_seq.load(Ordering::Relaxed).saturating_sub(1)
    }

    pub fn subscribe_events(&self) -> broadcast::Receiver<EventFrame> {
        self.event_tx.subscribe()
    }

    pub fn emit_event(&self, event: &str, payload: serde_json::Value) {
        let seq = self.next_seq.fetch_add(1, Ordering::Relaxed);
        let frame = EventFrame {
            seq,
            event: event.to_owned(),
            payload,
        };
        let _ = self.event_tx.send(frame);
    }

    /// Validates a block token on `nd7d.sock`, returning `(block_id, ProcessIdentity)`.
    pub fn lookup_token(&self, token: &str) -> Option<(BlockId, ProcessIdentity)> {
        let inner = self.inner.lock().expect("state lock poisoned");
        inner.tokens.get(token).copied()
    }

    /// Terminates every running block and clears all sessions (used on `server.stop` / signals).
    pub fn shutdown_all_blocks(&self) {
        let runtimes: Vec<Arc<BlockRuntime>> = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            let mut rts = Vec::new();
            for s in inner.sessions.drain(..) {
                for w in s.windows {
                    for (_, b) in w.blocks {
                        rts.push(b.runtime);
                    }
                }
            }
            inner.tokens.clear();
            rts
        };
        for rt in runtimes {
            rt.terminate();
        }
    }

    fn spawn_block_runtime(
        self: &Arc<Self>,
        opts: SpawnOpts,
    ) -> Result<Arc<BlockRuntime>, RpcError> {
        let cwd_path = match opts.cwd {
            Some(c) if !c.is_empty() => PathBuf::from(c),
            _ => self.home.clone(),
        };
        if !cwd_path.is_dir() {
            return Err(RpcError::new(
                ErrorCode::InvalidParams,
                format!(
                    "cwd does not exist or is not a directory: {}",
                    cwd_path.display()
                ),
            ));
        }

        let spec = SpawnSpec {
            block_id: opts.block_id,
            argv: opts.argv.unwrap_or_default(),
            cwd: cwd_path,
            cols: opts.cols.unwrap_or(DEFAULT_COLS),
            rows: opts.rows.unwrap_or(DEFAULT_ROWS),
            sandboxed: !opts.no_sandbox,
            home: self.home.clone(),
            owner_sock: self.owner_sock.clone(),
            block_sock: self.block_sock.clone(),
            token: opts.token,
            nd7_bin: self.nd7_bin.clone(),
        };

        let weak = Arc::downgrade(self);
        let on_exit = Box::new(move |bid: BlockId, exit_code: Option<i32>| {
            if let Some(state) = weak.upgrade() {
                let session_id = state.find_session_of_block(bid);
                state.emit_event(
                    "block.exited",
                    json!({
                        "session": session_id,
                        "block": bid,
                        "exit_code": exit_code,
                    }),
                );
            }
        });

        let runtime = BlockRuntime::spawn(spec, on_exit).map_err(|e| {
            RpcError::new(ErrorCode::Internal, format!("failed to spawn block: {e}"))
        })?;
        Ok(Arc::new(runtime))
    }

    fn find_session_of_block(&self, block_id: BlockId) -> Option<SessionId> {
        let inner = self.inner.lock().expect("state lock poisoned");
        for s in &inner.sessions {
            for w in &s.windows {
                if w.blocks.contains_key(&block_id) {
                    return Some(s.id);
                }
            }
        }
        None
    }

    pub fn session_create(
        self: &Arc<Self>,
        principal: Principal,
        params: SessionCreateParams,
    ) -> Result<SessionCreateResult, RpcError> {
        check_no_sandbox(principal, params.no_sandbox)?;
        let label = normalize_label(params.label)?;

        {
            let inner = self.inner.lock().expect("state lock poisoned");
            if inner.sessions.len() >= MAX_SESSIONS {
                return Err(RpcError::new(
                    ErrorCode::LimitExceeded,
                    format!("maximum of {MAX_SESSIONS} sessions reached"),
                ));
            }
        }

        let session_id = SessionId::new_v7();
        let window_id = WindowId::new_v7();
        let block_id = BlockId::new_v7();
        let token = generate_token();
        let creator = match principal {
            Principal::Owner => None,
            Principal::Block(b) => Some(b),
        };

        let runtime = self.spawn_block_runtime(SpawnOpts {
            block_id,
            argv: params.argv,
            cwd: params.cwd,
            cols: params.cols,
            rows: params.rows,
            no_sandbox: params.no_sandbox,
            token: token.clone(),
        })?;
        let proc_id = runtime.process_identity();

        let block_entry = BlockEntry {
            id: block_id,
            label: None,
            creator,
            token: token.clone(),
            runtime,
        };

        let mut blocks = HashMap::new();
        blocks.insert(block_id, block_entry);
        let window = WindowEntry {
            id: window_id,
            label: None,
            layout: LayoutNode::Leaf { block: block_id },
            focused_block: block_id,
            zoomed_block: None,
            blocks,
        };
        let session = SessionEntry {
            id: session_id,
            label,
            revision: 1,
            active_window: window_id,
            windows: vec![window],
        };
        let view = session.view();

        {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            if inner.sessions.len() >= MAX_SESSIONS {
                drop(session);
                return Err(RpcError::new(
                    ErrorCode::LimitExceeded,
                    format!("maximum of {MAX_SESSIONS} sessions reached"),
                ));
            }
            inner.tokens.insert(token, (block_id, proc_id));
            inner.sessions.push(session);
        }

        self.emit_event(
            "session.created",
            json!({
                "session": session_id,
                "window": window_id,
                "block": block_id,
                "revision": view.revision,
            }),
        );

        Ok(SessionCreateResult {
            session: view,
            window_id,
            block_id,
        })
    }

    pub fn session_list(&self) -> SessionListResult {
        let inner = self.inner.lock().expect("state lock poisoned");
        SessionListResult {
            sessions: inner.sessions.iter().map(SessionEntry::summary).collect(),
        }
    }

    pub fn session_view(&self, session_id: SessionId) -> Result<SessionView, RpcError> {
        let inner = self.inner.lock().expect("state lock poisoned");
        inner
            .sessions
            .iter()
            .find(|s| s.id == session_id)
            .map(SessionEntry::view)
            .ok_or_else(|| {
                RpcError::new(
                    ErrorCode::NotFound,
                    format!("session not found: {session_id}"),
                )
            })
    }

    pub fn session_destroy(&self, session_id: SessionId) -> Result<bool, RpcError> {
        let removed = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            let pos = inner
                .sessions
                .iter()
                .position(|s| s.id == session_id)
                .ok_or_else(|| {
                    RpcError::new(
                        ErrorCode::NotFound,
                        format!("session not found: {session_id}"),
                    )
                })?;
            let session = inner.sessions.remove(pos);
            let mut rts = Vec::new();
            for w in session.windows {
                for (_, b) in w.blocks {
                    inner.tokens.remove(&b.token);
                    rts.push(b.runtime);
                }
            }
            rts
        };

        for rt in removed {
            rt.terminate();
        }
        self.emit_event("session.destroyed", json!({ "session": session_id }));
        Ok(true)
    }

    pub fn session_set_label(
        &self,
        params: SessionSetLabelParams,
    ) -> Result<SessionView, RpcError> {
        let label = normalize_label(params.label)?;
        let view = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            let session = inner
                .sessions
                .iter_mut()
                .find(|s| s.id == params.session)
                .ok_or_else(|| {
                    RpcError::new(
                        ErrorCode::NotFound,
                        format!("session not found: {}", params.session),
                    )
                })?;
            session.label = label;
            session.revision += 1;
            session.view()
        };
        self.emit_event(
            "session.updated",
            json!({ "session": view.id, "revision": view.revision }),
        );
        Ok(view)
    }

    pub fn session_new_window(
        self: &Arc<Self>,
        principal: Principal,
        params: SessionNewWindowParams,
    ) -> Result<SessionNewWindowResult, RpcError> {
        check_no_sandbox(principal, params.no_sandbox)?;
        let label = normalize_label(params.label)?;

        {
            let inner = self.inner.lock().expect("state lock poisoned");
            let session = inner
                .sessions
                .iter()
                .find(|s| s.id == params.session)
                .ok_or_else(|| {
                    RpcError::new(
                        ErrorCode::NotFound,
                        format!("session not found: {}", params.session),
                    )
                })?;
            if session.windows.len() >= MAX_WINDOWS_PER_SESSION {
                return Err(RpcError::new(
                    ErrorCode::LimitExceeded,
                    format!("maximum of {MAX_WINDOWS_PER_SESSION} windows per session reached"),
                ));
            }
        }

        let window_id = WindowId::new_v7();
        let block_id = BlockId::new_v7();
        let token = generate_token();
        let creator = match principal {
            Principal::Owner => None,
            Principal::Block(b) => Some(b),
        };

        let runtime = self.spawn_block_runtime(SpawnOpts {
            block_id,
            argv: params.argv,
            cwd: params.cwd,
            cols: params.cols,
            rows: params.rows,
            no_sandbox: params.no_sandbox,
            token: token.clone(),
        })?;
        let proc_id = runtime.process_identity();

        let view = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            let Some(session) = inner.sessions.iter_mut().find(|s| s.id == params.session) else {
                runtime.terminate();
                return Err(RpcError::new(
                    ErrorCode::NotFound,
                    format!("session not found: {}", params.session),
                ));
            };
            if session.windows.len() >= MAX_WINDOWS_PER_SESSION {
                runtime.terminate();
                return Err(RpcError::new(
                    ErrorCode::LimitExceeded,
                    format!("maximum of {MAX_WINDOWS_PER_SESSION} windows per session reached"),
                ));
            }
            let mut blocks = HashMap::new();
            blocks.insert(
                block_id,
                BlockEntry {
                    id: block_id,
                    label: None,
                    creator,
                    token: token.clone(),
                    runtime,
                },
            );
            session.windows.push(WindowEntry {
                id: window_id,
                label,
                layout: LayoutNode::Leaf { block: block_id },
                focused_block: block_id,
                zoomed_block: None,
                blocks,
            });
            if params.focus {
                session.active_window = window_id;
            }
            session.revision += 1;
            let view = session.view();
            inner.tokens.insert(token, (block_id, proc_id));
            view
        };

        self.emit_event(
            "window.created",
            json!({
                "session": view.id,
                "window": window_id,
                "block": block_id,
                "revision": view.revision,
            }),
        );

        Ok(SessionNewWindowResult {
            session: view,
            window_id,
            block_id,
        })
    }

    pub fn session_new_split(
        self: &Arc<Self>,
        principal: Principal,
        params: SessionNewSplitParams,
    ) -> Result<SessionNewSplitResult, RpcError> {
        check_no_sandbox(principal, params.no_sandbox)?;
        let label = normalize_label(params.label)?;
        let ratio = match params.ratio {
            Some(r) => {
                tree::clamp_ratio(r).map_err(|msg| RpcError::new(ErrorCode::InvalidParams, msg))?
            }
            None => tree::DEFAULT_RATIO,
        };

        // Verify target block exists and window block limit is not exceeded before spawning.
        let default_cwd = {
            let inner = self.inner.lock().expect("state lock poisoned");
            let mut found = None;
            for s in &inner.sessions {
                for w in &s.windows {
                    if let Some(b) = w.blocks.get(&params.block) {
                        if w.blocks.len() >= MAX_BLOCKS_PER_WINDOW {
                            return Err(RpcError::new(
                                ErrorCode::LimitExceeded,
                                format!(
                                    "maximum of {MAX_BLOCKS_PER_WINDOW} blocks per window reached"
                                ),
                            ));
                        }
                        found = Some(b.runtime.cwd.to_string_lossy().into_owned());
                        break;
                    }
                }
            }
            found.ok_or_else(|| {
                RpcError::new(
                    ErrorCode::NotFound,
                    format!("block not found: {}", params.block),
                )
            })?
        };

        let split_id = SplitId::new_v7();
        let new_block_id = BlockId::new_v7();
        let token = generate_token();
        let creator = match principal {
            Principal::Owner => None,
            Principal::Block(b) => Some(b),
        };
        let cwd = params.cwd.or(Some(default_cwd));

        let runtime = self.spawn_block_runtime(SpawnOpts {
            block_id: new_block_id,
            argv: params.argv,
            cwd,
            cols: params.cols,
            rows: params.rows,
            no_sandbox: params.no_sandbox,
            token: token.clone(),
        })?;
        let proc_id = runtime.process_identity();

        let (view, window_id) = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            let mut target_loc = None;
            'outer: for (si, s) in inner.sessions.iter().enumerate() {
                for (wi, w) in s.windows.iter().enumerate() {
                    if w.blocks.contains_key(&params.block) {
                        target_loc = Some((si, wi));
                        break 'outer;
                    }
                }
            }
            let Some((si, wi)) = target_loc else {
                runtime.terminate();
                return Err(RpcError::new(
                    ErrorCode::NotFound,
                    format!("block not found: {}", params.block),
                ));
            };
            if inner.sessions[si].windows[wi].blocks.len() >= MAX_BLOCKS_PER_WINDOW {
                runtime.terminate();
                return Err(RpcError::new(
                    ErrorCode::LimitExceeded,
                    format!("maximum of {MAX_BLOCKS_PER_WINDOW} blocks per window reached"),
                ));
            }
            let session = &mut inner.sessions[si];
            let window = &mut session.windows[wi];
            let inserted = tree::split_block(
                &mut window.layout,
                params.block,
                params.direction,
                ratio,
                split_id,
                new_block_id,
            );
            if !inserted {
                runtime.terminate();
                return Err(RpcError::new(
                    ErrorCode::Internal,
                    "target block absent from layout tree",
                ));
            }
            window.blocks.insert(
                new_block_id,
                BlockEntry {
                    id: new_block_id,
                    label,
                    creator,
                    token: token.clone(),
                    runtime,
                },
            );
            window.zoomed_block = None;
            if params.focus {
                window.focused_block = new_block_id;
                session.active_window = window.id;
            }
            let wid = window.id;
            session.revision += 1;
            let view = session.view();
            inner.tokens.insert(token, (new_block_id, proc_id));
            (view, wid)
        };

        self.emit_event(
            "block.created",
            json!({
                "session": view.id,
                "window": window_id,
                "split": split_id,
                "block": new_block_id,
                "revision": view.revision,
            }),
        );

        Ok(SessionNewSplitResult {
            session: view,
            window_id,
            split_id,
            block_id: new_block_id,
        })
    }

    pub fn session_close_window(
        &self,
        session_id: SessionId,
        window_id: WindowId,
    ) -> Result<SessionCloseWindowResult, RpcError> {
        let (runtimes, result) = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            let si = inner
                .sessions
                .iter()
                .position(|s| s.id == session_id)
                .ok_or_else(|| {
                    RpcError::new(
                        ErrorCode::NotFound,
                        format!("session not found: {session_id}"),
                    )
                })?;
            let wi = inner.sessions[si]
                .windows
                .iter()
                .position(|w| w.id == window_id)
                .ok_or_else(|| {
                    RpcError::new(
                        ErrorCode::NotFound,
                        format!("window not found: {window_id}"),
                    )
                })?;

            let win = inner.sessions[si].windows.remove(wi);
            let mut rts = Vec::new();
            for (_, b) in win.blocks {
                inner.tokens.remove(&b.token);
                rts.push(b.runtime);
            }

            if inner.sessions[si].windows.is_empty() {
                inner.sessions.remove(si);
                (
                    rts,
                    SessionCloseWindowResult {
                        session: None,
                        session_destroyed: true,
                    },
                )
            } else {
                let session = &mut inner.sessions[si];
                if session.active_window == window_id {
                    let next_idx = wi.min(session.windows.len() - 1);
                    session.active_window = session.windows[next_idx].id;
                }
                session.revision += 1;
                (
                    rts,
                    SessionCloseWindowResult {
                        session: Some(session.view()),
                        session_destroyed: false,
                    },
                )
            }
        };

        for rt in runtimes {
            rt.terminate();
        }

        if result.session_destroyed {
            self.emit_event("session.destroyed", json!({ "session": session_id }));
        } else if let Some(view) = &result.session {
            self.emit_event(
                "window.closed",
                json!({ "session": session_id, "window": window_id, "revision": view.revision }),
            );
        }
        Ok(result)
    }

    pub fn session_focus_block(&self, block_id: BlockId) -> Result<SessionView, RpcError> {
        let view = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            let mut found = None;
            'outer: for (si, s) in inner.sessions.iter().enumerate() {
                for (wi, w) in s.windows.iter().enumerate() {
                    if w.blocks.contains_key(&block_id) {
                        found = Some((si, wi));
                        break 'outer;
                    }
                }
            }
            let (si, wi) = found.ok_or_else(|| {
                RpcError::new(ErrorCode::NotFound, format!("block not found: {block_id}"))
            })?;
            let session = &mut inner.sessions[si];
            let window = &mut session.windows[wi];
            window.focused_block = block_id;
            if window.zoomed_block.is_some() && window.zoomed_block != Some(block_id) {
                window.zoomed_block = None;
            }
            session.active_window = window.id;
            session.revision += 1;
            session.view()
        };
        self.emit_event(
            "session.updated",
            json!({ "session": view.id, "revision": view.revision }),
        );
        Ok(view)
    }

    pub fn session_focus_direction(
        &self,
        session_id: SessionId,
        window_id: Option<WindowId>,
        direction: FocusDirection,
    ) -> Result<SessionView, RpcError> {
        let view = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            let session = inner
                .sessions
                .iter_mut()
                .find(|s| s.id == session_id)
                .ok_or_else(|| {
                    RpcError::new(
                        ErrorCode::NotFound,
                        format!("session not found: {session_id}"),
                    )
                })?;
            let target_wid = window_id.unwrap_or(session.active_window);
            let window = session
                .windows
                .iter_mut()
                .find(|w| w.id == target_wid)
                .ok_or_else(|| {
                    RpcError::new(
                        ErrorCode::NotFound,
                        format!("window not found: {target_wid}"),
                    )
                })?;
            if let Some(next) =
                tree::focus_direction(&window.layout, window.focused_block, direction)
            {
                window.focused_block = next;
                window.zoomed_block = None;
                session.revision += 1;
            }
            session.view()
        };
        self.emit_event(
            "session.updated",
            json!({ "session": view.id, "revision": view.revision }),
        );
        Ok(view)
    }

    pub fn session_zoom_block(
        &self,
        params: SessionZoomBlockParams,
    ) -> Result<SessionView, RpcError> {
        let view = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            let mut found = None;
            'outer: for (si, s) in inner.sessions.iter().enumerate() {
                for (wi, w) in s.windows.iter().enumerate() {
                    if w.blocks.contains_key(&params.block) {
                        found = Some((si, wi));
                        break 'outer;
                    }
                }
            }
            let (si, wi) = found.ok_or_else(|| {
                RpcError::new(
                    ErrorCode::NotFound,
                    format!("block not found: {}", params.block),
                )
            })?;
            let session = &mut inner.sessions[si];
            let window = &mut session.windows[wi];
            let zoom_on = match params.zoomed {
                Some(z) => z,
                None => window.zoomed_block != Some(params.block),
            };
            if zoom_on {
                window.focused_block = params.block;
                window.zoomed_block = Some(params.block);
                session.active_window = window.id;
            } else if window.zoomed_block == Some(params.block) || params.zoomed == Some(false) {
                window.zoomed_block = None;
            }
            session.revision += 1;
            session.view()
        };
        self.emit_event(
            "session.updated",
            json!({ "session": view.id, "revision": view.revision }),
        );
        Ok(view)
    }

    pub fn session_resize_pane(
        &self,
        params: SessionResizePaneParams,
    ) -> Result<SessionView, RpcError> {
        let view = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            let mut updated_view = None;
            for session in &mut inner.sessions {
                for window in &mut session.windows {
                    match tree::resize_split(
                        &mut window.layout,
                        params.split,
                        params.ratio,
                        params.delta,
                    ) {
                        Ok(true) => {
                            session.revision += 1;
                            updated_view = Some(session.view());
                            break;
                        }
                        Ok(false) => {}
                        Err(msg) => return Err(RpcError::new(ErrorCode::InvalidParams, msg)),
                    }
                }
                if updated_view.is_some() {
                    break;
                }
            }
            updated_view.ok_or_else(|| {
                RpcError::new(
                    ErrorCode::NotFound,
                    format!("split not found: {}", params.split),
                )
            })?
        };
        self.emit_event(
            "session.updated",
            json!({ "session": view.id, "revision": view.revision }),
        );
        Ok(view)
    }

    pub fn session_swap_blocks(
        &self,
        params: SessionSwapBlocksParams,
    ) -> Result<SessionView, RpcError> {
        let view = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            let mut updated_view = None;
            for session in &mut inner.sessions {
                for window in &mut session.windows {
                    if window.blocks.contains_key(&params.a)
                        && window.blocks.contains_key(&params.b)
                    {
                        if tree::swap_blocks(&mut window.layout, params.a, params.b) {
                            session.revision += 1;
                            updated_view = Some(session.view());
                        }
                        break;
                    }
                }
                if updated_view.is_some() {
                    break;
                }
            }
            updated_view.ok_or_else(|| {
                RpcError::new(
                    ErrorCode::NotFound,
                    format!(
                        "blocks {} and {} not found in the same window",
                        params.a, params.b
                    ),
                )
            })?
        };
        self.emit_event(
            "session.updated",
            json!({ "session": view.id, "revision": view.revision }),
        );
        Ok(view)
    }

    pub fn block_close(&self, block_id: BlockId) -> Result<BlockCloseResult, RpcError> {
        let (runtime, session_id, result) = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            let mut loc = None;
            'outer: for (si, s) in inner.sessions.iter().enumerate() {
                for (wi, w) in s.windows.iter().enumerate() {
                    if w.blocks.contains_key(&block_id) {
                        loc = Some((si, wi));
                        break 'outer;
                    }
                }
            }
            let (si, wi) = loc.ok_or_else(|| {
                RpcError::new(ErrorCode::NotFound, format!("block not found: {block_id}"))
            })?;

            let session_id = inner.sessions[si].id;
            let entry = inner.sessions[si].windows[wi]
                .blocks
                .remove(&block_id)
                .expect("block verified present");
            inner.tokens.remove(&entry.token);

            let old_layout = std::mem::replace(
                &mut inner.sessions[si].windows[wi].layout,
                LayoutNode::Leaf { block: block_id },
            );
            let (new_layout, _, next_focus) = tree::remove_block(old_layout, block_id);

            let res = match new_layout {
                Some(layout) => {
                    let session = &mut inner.sessions[si];
                    let window = &mut session.windows[wi];
                    window.layout = layout;
                    if window.focused_block == block_id {
                        window.focused_block =
                            next_focus.unwrap_or_else(|| tree::first_leaf(&window.layout));
                    }
                    if window.zoomed_block == Some(block_id) {
                        window.zoomed_block = None;
                    }
                    session.revision += 1;
                    BlockCloseResult {
                        session: Some(session.view()),
                        session_destroyed: false,
                    }
                }
                None => {
                    let removed_wid = inner.sessions[si].windows[wi].id;
                    inner.sessions[si].windows.remove(wi);
                    if inner.sessions[si].windows.is_empty() {
                        inner.sessions.remove(si);
                        BlockCloseResult {
                            session: None,
                            session_destroyed: true,
                        }
                    } else {
                        let session = &mut inner.sessions[si];
                        if session.active_window == removed_wid {
                            let idx = wi.min(session.windows.len() - 1);
                            session.active_window = session.windows[idx].id;
                        }
                        session.revision += 1;
                        BlockCloseResult {
                            session: Some(session.view()),
                            session_destroyed: false,
                        }
                    }
                }
            };
            (entry.runtime, session_id, res)
        };

        runtime.terminate();

        if result.session_destroyed {
            self.emit_event("session.destroyed", json!({ "session": session_id }));
        } else if let Some(view) = &result.session {
            self.emit_event(
                "block.closed",
                json!({ "session": session_id, "block": block_id, "revision": view.revision }),
            );
        }
        Ok(result)
    }

    pub fn block_runtime(&self, block_id: BlockId) -> Result<Arc<BlockRuntime>, RpcError> {
        let inner = self.inner.lock().expect("state lock poisoned");
        for s in &inner.sessions {
            for w in &s.windows {
                if let Some(b) = w.blocks.get(&block_id) {
                    return Ok(Arc::clone(&b.runtime));
                }
            }
        }
        Err(RpcError::new(
            ErrorCode::NotFound,
            format!("block not found: {block_id}"),
        ))
    }

    pub fn block_input(&self, params: BlockInputParams) -> Result<BlockInputResult, RpcError> {
        let rt = self.block_runtime(params.block)?;
        let mut buf = Vec::new();
        for part in &params.parts {
            match part {
                InputPart::Paste { text } => {
                    buf.extend_from_slice(&rt.encode_paste(text));
                }
                InputPart::Key { key } => {
                    let encoded = rt
                        .encode_key(key)
                        .map_err(|msg| RpcError::new(ErrorCode::InvalidParams, msg))?;
                    buf.extend_from_slice(&encoded);
                }
                InputPart::Raw { bytes_b64 } => {
                    let raw = BASE64.decode(bytes_b64).map_err(|e| {
                        RpcError::new(ErrorCode::InvalidParams, format!("invalid base64: {e}"))
                    })?;
                    buf.extend_from_slice(&raw);
                }
            }
        }
        let written = rt
            .write_raw(&buf)
            .map_err(|e| RpcError::new(ErrorCode::Internal, format!("PTY write failed: {e}")))?;
        Ok(BlockInputResult {
            bytes_written: written,
        })
    }

    pub fn block_capture(
        &self,
        params: BlockCaptureParams,
    ) -> Result<BlockCaptureResult, RpcError> {
        let rt = self.block_runtime(params.block)?;
        let (content, cols, rows) = rt.capture(params.format, params.trim, params.unwrap);
        Ok(BlockCaptureResult {
            content,
            format: params.format,
            cols,
            rows,
        })
    }

    pub fn block_exit_watcher(
        &self,
        block_id: BlockId,
    ) -> Result<watch::Receiver<ExitState>, RpcError> {
        let rt = self.block_runtime(block_id)?;
        Ok(rt.exit_watcher())
    }

    pub fn block_set_label(&self, params: BlockSetLabelParams) -> Result<BlockView, RpcError> {
        let label = normalize_label(params.label)?;
        let (session_id, rev, view) = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            let mut found = None;
            'outer: for (si, s) in inner.sessions.iter().enumerate() {
                for (wi, w) in s.windows.iter().enumerate() {
                    if w.blocks.contains_key(&params.block) {
                        found = Some((si, wi));
                        break 'outer;
                    }
                }
            }
            let (si, wi) = found.ok_or_else(|| {
                RpcError::new(
                    ErrorCode::NotFound,
                    format!("block not found: {}", params.block),
                )
            })?;
            let session = &mut inner.sessions[si];
            let block = session.windows[wi]
                .blocks
                .get_mut(&params.block)
                .expect("block present");
            block.label = label;
            let view = block.view();
            session.revision += 1;
            (session.id, session.revision, view)
        };
        self.emit_event(
            "block.updated",
            json!({ "session": session_id, "block": view.id, "revision": rev }),
        );
        Ok(view)
    }

    pub fn block_respawn(
        self: &Arc<Self>,
        principal: Principal,
        params: BlockRespawnParams,
    ) -> Result<BlockView, RpcError> {
        check_no_sandbox(principal, params.no_sandbox)?;

        let (prev_argv, prev_cwd, cols, rows, prev_sandboxed, token) = {
            let inner = self.inner.lock().expect("state lock poisoned");
            let mut info = None;
            'outer: for s in &inner.sessions {
                for w in &s.windows {
                    if let Some(b) = w.blocks.get(&params.block) {
                        let (c, r) = b.runtime.dims();
                        info = Some((
                            b.runtime.argv.clone(),
                            b.runtime.cwd.to_string_lossy().into_owned(),
                            c,
                            r,
                            b.runtime.sandboxed,
                            b.token.clone(),
                        ));
                        break 'outer;
                    }
                }
            }
            info.ok_or_else(|| {
                RpcError::new(
                    ErrorCode::NotFound,
                    format!("block not found: {}", params.block),
                )
            })?
        };

        let effective_no_sandbox = if params.no_sandbox {
            true
        } else {
            !prev_sandboxed && principal == Principal::Owner
        };
        let argv = params.argv.or(Some(prev_argv));
        let cwd = params.cwd.or(Some(prev_cwd));

        let new_rt = self.spawn_block_runtime(SpawnOpts {
            block_id: params.block,
            argv,
            cwd,
            cols: Some(cols),
            rows: Some(rows),
            no_sandbox: effective_no_sandbox,
            token: token.clone(),
        })?;
        let new_proc_id = new_rt.process_identity();

        let (old_rt, session_id, rev, view) = {
            let mut inner = self.inner.lock().expect("state lock poisoned");
            let mut found = None;
            'outer: for (si, s) in inner.sessions.iter().enumerate() {
                for (wi, w) in s.windows.iter().enumerate() {
                    if w.blocks.contains_key(&params.block) {
                        found = Some((si, wi));
                        break 'outer;
                    }
                }
            }
            let Some((si, wi)) = found else {
                new_rt.terminate();
                return Err(RpcError::new(
                    ErrorCode::NotFound,
                    format!("block not found: {}", params.block),
                ));
            };
            let session = &mut inner.sessions[si];
            let block = session.windows[wi]
                .blocks
                .get_mut(&params.block)
                .expect("block present");
            let old = std::mem::replace(&mut block.runtime, new_rt);
            let view = block.view();
            session.revision += 1;
            let sid = session.id;
            let rev = session.revision;
            inner.tokens.insert(token, (params.block, new_proc_id));
            (old, sid, rev, view)
        };

        old_rt.terminate();
        self.emit_event(
            "block.respawned",
            json!({ "session": session_id, "block": view.id, "revision": rev }),
        );
        Ok(view)
    }
}

fn check_no_sandbox(principal: Principal, no_sandbox: bool) -> Result<(), RpcError> {
    if no_sandbox && principal != Principal::Owner {
        return Err(RpcError::new(
            ErrorCode::PermissionDenied,
            "--no-sandbox is only permitted on owner.sock",
        ));
    }
    Ok(())
}

fn normalize_label(label: Option<String>) -> Result<Option<String>, RpcError> {
    match label {
        None => Ok(None),
        Some(s) if s.is_empty() => Ok(None),
        Some(s) => {
            validate_label(&s)
                .map_err(|e| RpcError::new(ErrorCode::InvalidParams, e.to_string()))?;
            Ok(Some(s))
        }
    }
}

fn generate_token() -> String {
    let mut bytes = [0u8; 32];
    OsRng.fill_bytes(&mut bytes);
    let mut out = String::with_capacity(64);
    for b in bytes {
        out.push_str(&format!("{b:02x}"));
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn no_sandbox_is_denied_for_block_principal() {
        let block = BlockId::new_v7();
        assert!(check_no_sandbox(Principal::Owner, true).is_ok());
        assert!(check_no_sandbox(Principal::Block(block), false).is_ok());
        let err = check_no_sandbox(Principal::Block(block), true).unwrap_err();
        assert_eq!(err.code, ErrorCode::PermissionDenied);
    }

    #[test]
    fn token_is_256_bit_hex_and_unique() {
        let a = generate_token();
        let b = generate_token();
        assert_eq!(a.len(), 64);
        assert!(a.chars().all(|c| c.is_ascii_hexdigit()));
        assert_ne!(a, b);
    }
}
