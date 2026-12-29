//! Dual Unix-socket server (`owner.sock` + `aimd.sock`), JSON-RPC control
//! plane, capability-checked event streaming, BLAKE3 audit logging, and
//! batched binary data plane.

use std::{
    fs, io,
    os::unix::fs::{DirBuilderExt, MetadataExt, PermissionsExt},
    path::{Path, PathBuf},
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    time::{Duration, Instant},
};

use bytes::Bytes;
use nd7_proto::{
    PROTOCOL_VERSION,
    control::{ErrorCode, EventFrame, MAX_CONTROL_FRAME_BYTES, Request, Response, RpcError},
    data::{
        DEFAULT_MAX_UPLOAD_BYTES, FRAME_FILE_CHUNK, FRAME_FILE_CHUNK_ZSTD, FRAME_FILE_END,
        FRAME_INPUT, FRAME_PTY_OUTPUT, FRAME_PTY_OUTPUT_ZSTD, FRAME_RESIZE, FRAME_VT_SNAPSHOT,
        FRAME_VT_SNAPSHOT_ZSTD, FRAME_VT_VIEWPORT_ZSTD, MAX_DATA_FRAME_BYTES, MAX_FILE_CHUNK_BYTES,
        ResizePayload, ZSTD_OUTPUT_THRESHOLD_BYTES, compress_frame_payload,
        decompress_frame_payload, encode_data_header,
    },
    id::{BlockId, SessionId},
    methods::{
        BlockCaptureParams, BlockCloseParams, BlockInputParams, BlockReportStatusParams,
        BlockRespawnParams, BlockSetLabelParams, BlockWaitParams, BlockWaitResult,
        DataAttachParams, DataAttachResult, FileUploadCompleteResult, FileUploadParams,
        FileUploadReadyResult, GrantListParams, GrantModifyParams, HelpAllResult, HostAddParams,
        HostRemoveParams, HostSessionsParams, HostTargetParams, HostUpgradeParams,
        RemoteIssueTicketParams, ServerSnapshotResult, ServerStopParams, ServerStopResult,
        ServerVersionResult, ServerWhoamiResult, SessionAttachParams, SessionAttachResult,
        SessionCloseWindowParams, SessionCreateParams, SessionDestroyParams, SessionDestroyResult,
        SessionFocusBlockParams, SessionFocusDirectionParams, SessionNewSplitParams,
        SessionNewWindowParams, SessionReorderParams, SessionResizePaneParams,
        SessionSetLabelParams, SessionSwapBlocksParams, SessionViewParams, SessionZoomBlockParams,
        WindowMoveParams, WindowSetLabelParams, all_method_docs,
    },
    permissions::{
        PermissionCancelParams, PermissionIssueDelegateTokenParams, PermissionListParams,
        PermissionMarkConsumedParams, PermissionMyPermissionsParams, PermissionRequestParams,
        PermissionRequestView, PermissionResolveParams, PermissionWaitParams,
    },
};
use serde::de::DeserializeOwned;
use serde_json::Value;
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    net::{UnixListener, UnixStream},
    sync::{broadcast, mpsc},
};

use sha2::{Digest, Sha256};

use crate::{
    file_staging::{
        DEFAULT_STAGING_QUOTA_BYTES, DEFAULT_STAGING_TTL, StagedPartGuard, default_staging_dir,
        generate_upload_id, is_valid_sha256_hex, sweep_staging_dir,
    },
    peer::{PeerCred, current_uid, is_descendant_of_verified, peer_cred},
    state::{Principal, ServerState},
};

/// Maximum batched bytes coalesced into a single `0x01` data-plane frame.
const DATA_BATCH_MAX_BYTES: usize = 256 * 1024;
/// Backlog threshold (bytes) above which a `remote_pacing` stream switches to viewport-only resync.
const REMOTE_PACING_LAG_BYTES: usize = 64 * 1024;
/// Write duration above which a `remote_pacing` stream treats the link as congested.
const REMOTE_PACING_STALL_THRESHOLD: Duration = Duration::from_millis(200);
/// Minimum interval between viewport-only congestion resync frames (max 4 Hz).
const REMOTE_PACING_VIEWPORT_COOLDOWN: Duration = Duration::from_millis(250);
/// Concurrent connection cap for `owner.sock` (prevents task/FD exhaustion).
const MAX_OWNER_CONNS: usize = 256;
/// Concurrent connection cap for `aimd.sock` (prevents block-side DoS).
const MAX_BLOCK_CONNS: usize = 128;
/// Maximum time allowed for an unauthenticated client to send its initial request frame.
const PRE_AUTH_READ_TIMEOUT: Duration = Duration::from_secs(5);
/// Backoff after socket accept errors (`EMFILE`/`ENFILE`) to avoid 100% CPU spin.
const ACCEPT_ERR_BACKOFF: Duration = Duration::from_millis(50);
/// Periodic capability re-check interval for non-owner `data.attach` streams.
const DATA_ATTACH_CAP_RECHECK: Duration = Duration::from_secs(1);
/// Maximum initial reservation before incrementally reading a length-prefixed frame.
const MAX_FRAME_INITIAL_RESERVE: usize = 64 * 1024;

struct AbortOnDrop(Option<tokio::task::JoinHandle<()>>);

impl Drop for AbortOnDrop {
    fn drop(&mut self) {
        if let Some(handle) = self.0.take() {
            handle.abort();
        }
    }
}

/// Which listener socket accepted a peer connection.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum SocketKind {
    Owner,
    Block,
}

/// On-disk filesystem identity `(st_dev, st_ino)` recorded when binding a Unix
/// socket so an exiting daemon never unlinks a replacement daemon's socket.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SocketFileIdentity {
    pub dev: u64,
    pub ino: u64,
}

impl SocketFileIdentity {
    pub fn from_path(path: &Path) -> io::Result<Self> {
        let meta = fs::symlink_metadata(path)?;
        Ok(Self {
            dev: meta.dev(),
            ino: meta.ino(),
        })
    }
}

/// Unlinks `path` only if it still exists with the exact `(st_dev, st_ino)` in
/// `expected`. Returns `Ok(true)` if removed, `Ok(false)` if missing or replaced.
pub fn unlink_if_matches(path: &Path, expected: SocketFileIdentity) -> io::Result<bool> {
    let meta = match fs::symlink_metadata(path) {
        Ok(m) => m,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(false),
        Err(e) => return Err(e),
    };
    if meta.dev() != expected.dev || meta.ino() != expected.ino {
        return Ok(false);
    }
    match fs::remove_file(path) {
        Ok(()) => Ok(true),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(false),
        Err(e) => Err(e),
    }
}

/// Bound listeners for `owner.sock` and `aimd.sock`, cleaned up on drop only
/// when the on-disk `(dev, ino)` still matches the bound socket.
pub struct SocketListeners {
    pub run_dir: PathBuf,
    pub owner_sock: PathBuf,
    pub block_sock: PathBuf,
    owner_identity: SocketFileIdentity,
    block_identity: SocketFileIdentity,
    owner_listener: UnixListener,
    block_listener: UnixListener,
}

impl SocketListeners {
    /// Creates `run_dir` (`0700`) and binds `owner.sock` (`0600`) and `aimd.sock` (`0600`).
    /// Refuses to overwrite a live socket; cleans up stale sockets left by a dead process.
    pub fn bind(run_dir: &Path) -> io::Result<Self> {
        if !run_dir.exists() {
            fs::DirBuilder::new()
                .recursive(true)
                .mode(0o700)
                .create(run_dir)?;
        }
        fs::set_permissions(run_dir, fs::Permissions::from_mode(0o700))?;

        let owner_sock = run_dir.join("owner.sock");
        let block_sock = run_dir.join("aimd.sock");

        prepare_socket_path(&owner_sock)?;
        prepare_socket_path(&block_sock)?;

        let owner_listener = UnixListener::bind(&owner_sock)?;
        fs::set_permissions(&owner_sock, fs::Permissions::from_mode(0o600))?;
        let owner_identity = SocketFileIdentity::from_path(&owner_sock)?;

        let block_listener = match UnixListener::bind(&block_sock) {
            Ok(l) => {
                fs::set_permissions(&block_sock, fs::Permissions::from_mode(0o600))?;
                l
            }
            Err(e) => {
                let _ = unlink_if_matches(&owner_sock, owner_identity);
                return Err(e);
            }
        };
        let block_identity = SocketFileIdentity::from_path(&block_sock)?;

        Ok(Self {
            run_dir: run_dir.to_path_buf(),
            owner_sock,
            block_sock,
            owner_identity,
            block_identity,
            owner_listener,
            block_listener,
        })
    }

    pub fn unlink_sockets(&self) {
        let _ = unlink_if_matches(&self.owner_sock, self.owner_identity);
        let _ = unlink_if_matches(&self.block_sock, self.block_identity);
    }
}

impl Drop for SocketListeners {
    fn drop(&mut self) {
        self.unlink_sockets();
    }
}

fn prepare_socket_path(path: &Path) -> io::Result<()> {
    if !path.exists() {
        return Ok(());
    }
    match std::os::unix::net::UnixStream::connect(path) {
        Ok(_) => Err(io::Error::new(
            io::ErrorKind::AddrInUse,
            format!("aimd is already listening on {}", path.display()),
        )),
        Err(_) => {
            fs::remove_file(path)?;
            Ok(())
        }
    }
}

/// Runs the `aimd` accept loops until `server.stop` or `SIGINT`/`SIGTERM`,
/// then terminates all blocks and removes both sockets.
pub async fn run_server(listeners: SocketListeners, state: Arc<ServerState>) -> io::Result<()> {
    let expected_uid = current_uid();
    let mut shutdown_rx = state.shutdown_receiver();

    let mut sigterm = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())?;
    let mut sigint = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::interrupt())?;
    let mut proc_poll = tokio::time::interval(std::time::Duration::from_millis(400));
    proc_poll.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);

    // Restore persisted sessions BEFORE accepting clients so the very first
    // `session.list` sees the restored workspace.
    if state.restore_policy().restore {
        let restored = state.restore_from_snapshot();
        if restored.sessions > 0 {
            eprintln!(
                "aimd: restored {} session(s), {} window(s), {} block(s) ({} resumed agent(s))",
                restored.sessions, restored.windows, restored.blocks, restored.resumed_agents
            );
        }
    }

    // Start Aim Roam Edge Hub background tasks (wake/IP watcher, autoconnect, idle reaper).
    state.remote_hub.start_background_tasks();

    // Background session checkpointer: debounced 2s structural saves + periodic
    // dirty-VT scrollback flushes so unexpected crashes/SIGKILL recover cleanly.
    let (checkpoint_stop_tx, mut checkpoint_stop_rx) = tokio::sync::watch::channel(false);
    let checkpoint_state = Arc::clone(&state);
    let checkpoint_task = tokio::spawn(async move {
        let policy = checkpoint_state.restore_policy();
        if !policy.save_enabled {
            return;
        }
        let vt_interval = Duration::from_secs(policy.checkpoint_interval_secs.max(5));
        let mut tick = tokio::time::interval(Duration::from_secs(2));
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        let mut last_saved_gen = checkpoint_state.snapshot_dirty_gen();
        let mut last_vt_flush = Instant::now();
        loop {
            tokio::select! {
                _ = tick.tick() => {}
                _ = checkpoint_stop_rx.changed() => {
                    if *checkpoint_stop_rx.borrow() {
                        break;
                    }
                    continue;
                }
            }
            if *checkpoint_stop_rx.borrow() {
                break;
            }
            let cur_gen = checkpoint_state.snapshot_dirty_gen();
            let struct_dirty = cur_gen != last_saved_gen;
            let vt_due = last_vt_flush.elapsed() >= vt_interval && checkpoint_state.has_dirty_vt();
            if !struct_dirty && !vt_due {
                continue;
            }
            let st = Arc::clone(&checkpoint_state);
            let include_vt = vt_due;
            match tokio::task::spawn_blocking(move || st.save_snapshot_now(include_vt, false)).await
            {
                Ok(Ok(_)) => {
                    last_saved_gen = cur_gen;
                    if include_vt {
                        last_vt_flush = Instant::now();
                    }
                }
                Ok(Err(e)) => eprintln!("aimd: background snapshot failed: {e}"),
                Err(_) => break,
            }
        }
    });

    // Background F6 expiry task: times out pending requests past deadline,
    // revokes expired TTL grants, and unlinks expired unused `once` grants.
    let expiry_state = Arc::clone(&state);
    let expiry_task = tokio::spawn(async move {
        let mut tick = tokio::time::interval(Duration::from_millis(250));
        loop {
            tick.tick().await;
            expiry_state.sweep_permission_expirations();
        }
    });

    // Background staging-dir sweep (startup + hourly) for `file.upload`.
    let staging_sweep_task = tokio::spawn(async move {
        let mut tick = tokio::time::interval(Duration::from_secs(3600));
        loop {
            tick.tick().await;
            let dir = default_staging_dir();
            let _ = tokio::task::spawn_blocking(move || {
                sweep_staging_dir(&dir, DEFAULT_STAGING_TTL, DEFAULT_STAGING_QUOTA_BYTES)
            })
            .await;
        }
    });

    let owner_conn_sem = Arc::new(tokio::sync::Semaphore::new(MAX_OWNER_CONNS));
    let block_conn_sem = Arc::new(tokio::sync::Semaphore::new(MAX_BLOCK_CONNS));
    let fg_poll_in_flight = Arc::new(AtomicBool::new(false));

    loop {
        tokio::select! {
            _ = proc_poll.tick() => {
                if fg_poll_in_flight
                    .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
                    .is_ok()
                {
                    let st = Arc::clone(&state);
                    let flag = Arc::clone(&fg_poll_in_flight);
                    tokio::task::spawn_blocking(move || {
                        st.poll_foreground_processes();
                        flag.store(false, Ordering::Release);
                    });
                }
            }
            res = listeners.owner_listener.accept() => {
                match res {
                    Ok((stream, _)) => {
                        match Arc::clone(&owner_conn_sem).try_acquire_owned() {
                            Ok(permit) => {
                                let st = Arc::clone(&state);
                                tokio::spawn(async move {
                                    let _permit = permit;
                                    let _ = handle_connection(stream, SocketKind::Owner, expected_uid, st).await;
                                });
                            }
                            Err(_) => {
                                eprintln!("aimd: owner.sock connection cap ({MAX_OWNER_CONNS}) reached; dropping connection");
                                drop(stream);
                            }
                        }
                    }
                    Err(e) => {
                        eprintln!("aimd: owner.sock accept error: {e}");
                        tokio::time::sleep(ACCEPT_ERR_BACKOFF).await;
                    }
                }
            }
            res = listeners.block_listener.accept() => {
                match res {
                    Ok((stream, _)) => {
                        match Arc::clone(&block_conn_sem).try_acquire_owned() {
                            Ok(permit) => {
                                let st = Arc::clone(&state);
                                tokio::spawn(async move {
                                    let _permit = permit;
                                    let _ = handle_connection(stream, SocketKind::Block, expected_uid, st).await;
                                });
                            }
                            Err(_) => {
                                eprintln!("aimd: aimd.sock connection cap ({MAX_BLOCK_CONNS}) reached; dropping connection");
                                drop(stream);
                            }
                        }
                    }
                    Err(e) => {
                        eprintln!("aimd: aimd.sock accept error: {e}");
                        tokio::time::sleep(ACCEPT_ERR_BACKOFF).await;
                    }
                }
            }
            _ = shutdown_rx.changed() => {
                if *shutdown_rx.borrow() {
                    break;
                }
            }
            _ = sigterm.recv() => {
                break;
            }
            _ = sigint.recv() => {
                break;
            }
        }
    }

    expiry_task.abort();
    staging_sweep_task.abort();
    // Signal the background checkpointer to stop and await any in-flight
    // `spawn_blocking(save_snapshot_now)` before discarding or saving the final snapshot.
    let _ = checkpoint_stop_tx.send(true);
    let _ = tokio::time::timeout(Duration::from_secs(5), checkpoint_task).await;
    if state.should_discard_snapshot_on_stop() {
        let st = Arc::clone(&state);
        if let Ok(Err(e)) = tokio::task::spawn_blocking(move || st.discard_snapshot()).await {
            eprintln!("aimd: failed to discard session snapshot: {e}");
        }
    } else if state.restore_policy().save_enabled {
        let st = Arc::clone(&state);
        if let Ok(Err(e)) =
            tokio::task::spawn_blocking(move || st.save_snapshot_now(true, true)).await
        {
            eprintln!("aimd: failed to save final session snapshot: {e}");
        }
    }
    state.remote_hub.shutdown().await;
    let _ = state.quic_server.revoke_all();
    let shutdown_state = Arc::clone(&state);
    let _ = tokio::task::spawn_blocking(move || shutdown_state.shutdown_all_blocks()).await;
    let audit = Arc::clone(&state.audit);
    let _ = tokio::task::spawn_blocking(move || audit.flush(Duration::from_secs(1))).await;
    listeners.unlink_sockets();
    Ok(())
}

/// Serves an already-authenticated owner stream (e.g. from a remote QUIC stream
/// or `yamux` SSH-stdio bridge) through the exact same control/event/data plane
/// used by `owner.sock`.
pub async fn handle_owner_stream<S>(stream: S, state: Arc<ServerState>, uid: u32) -> io::Result<()>
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    let cred = PeerCred { uid, pid: None };
    handle_stream(stream, SocketKind::Owner, cred, state).await
}

async fn handle_connection(
    stream: UnixStream,
    socket_kind: SocketKind,
    expected_uid: u32,
    state: Arc<ServerState>,
) -> io::Result<()> {
    // Enforce kernel UID check (`getpeereid` / `SO_PEERCRED`) on BOTH sockets (ADR-0012).
    let cred = peer_cred(&stream)?;
    if cred.uid != expected_uid {
        return Ok(());
    }
    handle_stream(stream, socket_kind, cred, state).await
}

async fn handle_stream<S>(
    mut stream: S,
    socket_kind: SocketKind,
    cred: PeerCred,
    state: Arc<ServerState>,
) -> io::Result<()>
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    let mut frame_buf = Vec::with_capacity(4096);
    let first_req = match tokio::time::timeout(
        PRE_AUTH_READ_TIMEOUT,
        read_control_request(&mut stream, &mut frame_buf),
    )
    .await
    {
        Ok(Ok(Some(req))) => req,
        Ok(Ok(None)) => return Ok(()),
        Ok(Err(e)) => return Err(e),
        Err(_) => return Ok(()),
    };

    let principal = match authenticate(socket_kind, cred.pid, first_req.token.as_deref(), &state) {
        Ok(p) => p,
        Err(err) => {
            state.audit.record_api_call(
                None,
                &first_req.method,
                &first_req.params,
                err.code.as_str(),
            );
            let resp = Response::err(first_req.id, err);
            let _ = write_control_response(&mut stream, &resp).await;
            return Ok(());
        }
    };

    // Strict owner-only enforcement for remote host routing (no lateral movement by sandboxed blocks).
    if first_req.host.is_some() && principal != Principal::Owner {
        let err = RpcError::new(
            ErrorCode::PermissionDenied,
            "remote host routing is only permitted for owner principals",
        );
        state.audit.record_api_call(
            Some(principal),
            &first_req.method,
            &first_req.params,
            err.code.as_str(),
        );
        let _ = write_control_response(&mut stream, &Response::err(first_req.id, err)).await;
        return Ok(());
    }

    // Data plane upgrade on `data.attach`.
    if first_req.method == "data.attach" {
        if let Some(host) = first_req
            .host
            .as_deref()
            .filter(|h| !h.is_empty() && *h != "local")
            .map(ToOwned::to_owned)
        {
            return crate::remote::splicer::proxy_remote_data_attach(
                stream,
                host,
                first_req,
                Arc::clone(&state.remote_hub),
            )
            .await;
        }
        return handle_data_plane(stream, first_req, principal, state).await;
    }

    // Streaming binary file upload upgrade on `file.upload` (owner-only).
    if first_req.method == "file.upload" {
        if principal != Principal::Owner {
            let err = RpcError::new(
                ErrorCode::PermissionDenied,
                "file.upload is only permitted for owner principals",
            );
            state.audit.record_api_call(
                Some(principal),
                "file.upload",
                &first_req.params,
                err.code.as_str(),
            );
            let _ = write_control_response(&mut stream, &Response::err(first_req.id, err)).await;
            return Ok(());
        }
        if let Some(host) = first_req
            .host
            .as_deref()
            .filter(|h| !h.is_empty() && *h != "local")
            .map(ToOwned::to_owned)
        {
            return crate::remote::proxy_remote_file_upload(
                stream,
                host,
                first_req,
                Arc::clone(&state.remote_hub),
            )
            .await;
        }
        return handle_file_upload(stream, first_req, principal, state).await;
    }

    // Control plane connection (supports interleaved requests + `session.attach` events).
    let (mut reader, mut writer) = tokio::io::split(stream);
    let (out_tx, mut out_rx) = mpsc::channel::<Vec<u8>>(256);

    let writer_task = tokio::spawn(async move {
        while let Some(frame) = out_rx.recv().await {
            if frame.len() > MAX_CONTROL_FRAME_BYTES {
                eprintln!(
                    "aimd: dropping oversized control frame ({} > {MAX_CONTROL_FRAME_BYTES})",
                    frame.len()
                );
                break;
            }
            let header = (frame.len() as u32).to_be_bytes();
            if writer.write_all(&header).await.is_err() {
                break;
            }
            if writer.write_all(&frame).await.is_err() {
                break;
            }
            if writer.flush().await.is_err() {
                break;
            }
        }
        let _ = writer.shutdown().await;
    });

    let mut event_task: Option<tokio::task::JoinHandle<()>> = None;

    let mut current_req = Some(first_req);
    while let Some(req) = current_req {
        let req_principal = match authenticate(socket_kind, cred.pid, req.token.as_deref(), &state)
        {
            Ok(p) => p,
            Err(err) => {
                state
                    .audit
                    .record_api_call(None, &req.method, &req.params, err.code.as_str());
                let _ = send_json(&out_tx, &Response::err(req.id, err)).await;
                break;
            }
        };

        if req.method == "session.attach" {
            let audit_params = req.params.clone();
            let remote_host = req
                .host
                .as_deref()
                .filter(|h| !h.is_empty() && *h != "local")
                .map(ToOwned::to_owned);
            if let Some(host) = remote_host {
                if req_principal != Principal::Owner {
                    let err = RpcError::new(
                        ErrorCode::PermissionDenied,
                        "remote host routing is only permitted for owner principals",
                    );
                    state.audit.record_api_call(
                        Some(req_principal),
                        "session.attach",
                        &audit_params,
                        err.code.as_str(),
                    );
                    let _ = send_json(&out_tx, &Response::err(req.id, err)).await;
                } else {
                    match parse_params::<SessionAttachParams>(req.params) {
                        Ok(params) => {
                            if let Some(handle) = event_task.take() {
                                handle.abort();
                            }
                            match state
                                .remote_hub
                                .forward_session_attach(&host, req.id, params, out_tx.clone())
                                .await
                            {
                                Ok(maybe_handle) => {
                                    if out_tx.is_closed() {
                                        if let Some(handle) = maybe_handle {
                                            handle.abort();
                                        }
                                        break;
                                    }
                                    event_task = maybe_handle;
                                }
                                Err(err) => {
                                    let _ = send_json(&out_tx, &Response::err(req.id, err)).await;
                                }
                            }
                        }
                        Err(err) => {
                            let _ = send_json(&out_tx, &Response::err(req.id, err)).await;
                        }
                    }
                }
            } else if matches!(req_principal, Principal::ApproveDelegate(_)) {
                let err = RpcError::new(
                    ErrorCode::PermissionDenied,
                    "approve delegate token is not permitted to call `session.attach`",
                );
                state.audit.record_api_call(
                    Some(req_principal),
                    "session.attach",
                    &audit_params,
                    err.code.as_str(),
                );
                let _ = send_json(&out_tx, &Response::err(req.id, err)).await;
            } else {
                match parse_params::<SessionAttachParams>(req.params) {
                    Ok(params) => {
                        if let Some(sid) = params.session
                            && !state.can_read_session(req_principal, sid)
                        {
                            let err = RpcError::new(
                                ErrorCode::PermissionDenied,
                                format!("principal lacks `read` access to session {sid}"),
                            );
                            state.audit.record_api_call(
                                Some(req_principal),
                                "session.attach",
                                &audit_params,
                                err.code.as_str(),
                            );
                            let _ = send_json(&out_tx, &Response::err(req.id, err)).await;
                        } else {
                            if let Some(handle) = event_task.take() {
                                handle.abort();
                            }
                            let mut rx = state.subscribe_events();
                            let current_seq = state.current_seq();
                            state.audit.record_api_call(
                                Some(req_principal),
                                "session.attach",
                                &audit_params,
                                "ok",
                            );
                            let resp = Response::ok(
                                req.id,
                                serde_json::to_value(SessionAttachResult {
                                    subscribed: true,
                                    current_seq,
                                })
                                .expect("serializes"),
                            );
                            if send_json(&out_tx, &resp).await.is_err() {
                                break;
                            }
                            let ev_tx = out_tx.clone();
                            let filter_session = if params.all { None } else { params.session };
                            let ev_state = Arc::clone(&state);
                            event_task = Some(tokio::spawn(async move {
                                loop {
                                    match rx.recv().await {
                                        Ok(ev) => {
                                            if matches_event_access(
                                                &ev,
                                                filter_session,
                                                req_principal,
                                                &ev_state,
                                            ) && send_json(&ev_tx, &ev).await.is_err()
                                            {
                                                break;
                                            }
                                        }
                                        Err(broadcast::error::RecvError::Lagged(dropped)) => {
                                            let resync_ev = EventFrame {
                                                seq: ev_state.current_seq(),
                                                event: "server.resync_required".to_owned(),
                                                payload: serde_json::json!({ "dropped": dropped }),
                                            };
                                            if send_json(&ev_tx, &resync_ev).await.is_err() {
                                                break;
                                            }
                                        }
                                        Err(broadcast::error::RecvError::Closed) => break,
                                    }
                                }
                            }));
                        }
                    }
                    Err(err) => {
                        state.audit.record_api_call(
                            Some(req_principal),
                            "session.attach",
                            &audit_params,
                            err.code.as_str(),
                        );
                        let _ = send_json(&out_tx, &Response::err(req.id, err)).await;
                    }
                }
            }
        } else {
            let method = req.method.clone();
            let audit_params = req.params.clone();
            let is_remote = req
                .host
                .as_deref()
                .is_some_and(|h| !h.is_empty() && h != "local");
            if is_remote && req_principal != Principal::Owner {
                let err = RpcError::new(
                    ErrorCode::PermissionDenied,
                    "remote host routing is only permitted for owner principals",
                );
                state.audit.record_api_call(
                    Some(req_principal),
                    &method,
                    &audit_params,
                    err.code.as_str(),
                );
                let _ = send_json(&out_tx, &Response::err(req.id, err)).await;
                current_req = read_control_request(&mut reader, &mut frame_buf)
                    .await
                    .unwrap_or_default();
                continue;
            }
            // Guard: `server.stop` with a remote `host` stops the REMOTE daemon, never local `aimd`.
            let stop_after =
                !is_remote && method == "server.stop" && req_principal == Principal::Owner;
            let resp = if is_remote {
                let target_host = req.host.clone().unwrap_or_default();
                state.remote_hub.forward_rpc(&target_host, req).await
            } else {
                dispatch_rpc(req, req_principal, cred.uid, &state).await
            };
            let result_code = match &resp.error {
                None => "ok",
                Some(e) => e.code.as_str(),
            };
            state
                .audit
                .record_api_call(Some(req_principal), &method, &audit_params, result_code);
            let req_id = resp.id;
            if send_json(&out_tx, &resp).await.is_err() {
                let fallback = Response::err(
                    req_id,
                    RpcError::new(
                        ErrorCode::LimitExceeded,
                        format!(
                            "control response exceeds maximum frame size ({MAX_CONTROL_FRAME_BYTES} bytes)"
                        ),
                    ),
                );
                let _ = send_json(&out_tx, &fallback).await;
            }
            if stop_after {
                // Abort any active `session.attach` event task BEFORE dropping `out_tx`
                // so its cloned `ev_tx` cannot keep `out_rx` alive and deadlock `writer_task`.
                if let Some(handle) = event_task.take() {
                    handle.abort();
                }
                // Flush the `server.stop` response to the client (including QUIC/yamux
                // remote callers) before tearing down listeners and QUIC endpoints.
                drop(out_tx);
                let _ = writer_task.await;
                state.trigger_shutdown();
                return Ok(());
            }
        }

        current_req = read_control_request(&mut reader, &mut frame_buf)
            .await
            .unwrap_or_default();
    }

    if let Some(handle) = event_task {
        handle.abort();
    }
    drop(out_tx);
    let _ = writer_task.await;
    Ok(())
}

fn matches_event_access(
    ev: &EventFrame,
    filter: Option<SessionId>,
    principal: Principal,
    state: &ServerState,
) -> bool {
    if let Some(want) = filter {
        let want_str = want.to_string();
        if ev
            .payload
            .get("session")
            .and_then(Value::as_str)
            .is_none_or(|s| s != want_str)
        {
            return false;
        }
    }
    if principal == Principal::Owner {
        return true;
    }
    if matches!(principal, Principal::ApproveDelegate(_)) {
        return false;
    }
    if ev.event.starts_with("permission.") {
        return match principal {
            Principal::Block(caller) => ev
                .payload
                .get("block")
                .and_then(Value::as_str)
                .and_then(|s| s.parse::<BlockId>().ok())
                .is_some_and(|bid| bid == caller),
            _ => false,
        };
    }
    // Block principals only see events for sessions they have structural read on.
    match ev
        .payload
        .get("session")
        .and_then(Value::as_str)
        .and_then(|s| s.parse::<SessionId>().ok())
    {
        Some(sid) => state.can_read_session(principal, sid),
        None => false,
    }
}

fn authenticate(
    socket_kind: SocketKind,
    peer_pid: Option<u32>,
    token: Option<&str>,
    state: &ServerState,
) -> Result<Principal, RpcError> {
    match socket_kind {
        SocketKind::Owner => Ok(Principal::Owner),
        SocketKind::Block => {
            let Some(tok) = token else {
                return Err(RpcError::new(
                    ErrorCode::PermissionDenied,
                    "missing ND7_TOKEN on aimd.sock",
                ));
            };
            if let Some(delegate_id) = state.lookup_delegate_token(tok) {
                return Ok(Principal::ApproveDelegate(delegate_id));
            }
            let Some((block_id, proc_id)) = state.lookup_token(tok) else {
                return Err(RpcError::new(
                    ErrorCode::PermissionDenied,
                    "invalid ND7_TOKEN",
                ));
            };
            let Some(pid) = peer_pid else {
                return Err(RpcError::new(
                    ErrorCode::PermissionDenied,
                    "could not verify peer PID for block token",
                ));
            };
            if !is_descendant_of_verified(pid, proc_id) {
                return Err(RpcError::new(
                    ErrorCode::PermissionDenied,
                    "peer process does not descend from token's block",
                ));
            }
            Ok(Principal::Block(block_id))
        }
    }
}

async fn handle_file_upload<S>(
    mut stream: S,
    req: Request,
    principal: Principal,
    state: Arc<ServerState>,
) -> io::Result<()>
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    let audit_params = req.params.clone();
    let params = match parse_params::<FileUploadParams>(req.params) {
        Ok(p) => p,
        Err(err) => {
            state.audit.record_api_call(
                Some(principal),
                "file.upload",
                &audit_params,
                err.code.as_str(),
            );
            let _ = write_control_response(&mut stream, &Response::err(req.id, err)).await;
            return Ok(());
        }
    };

    if params.size > DEFAULT_MAX_UPLOAD_BYTES {
        let err = RpcError::new(
            ErrorCode::LimitExceeded,
            format!(
                "file size {} bytes exceeds maximum allowed upload size ({} bytes)",
                params.size, DEFAULT_MAX_UPLOAD_BYTES
            ),
        );
        state.audit.record_api_call(
            Some(principal),
            "file.upload",
            &audit_params,
            err.code.as_str(),
        );
        let _ = write_control_response(&mut stream, &Response::err(req.id, err)).await;
        return Ok(());
    }

    if !is_valid_sha256_hex(&params.sha256) {
        let err = RpcError::new(
            ErrorCode::InvalidParams,
            "sha256 must be a 64-character lowercase hexadecimal digest",
        );
        state.audit.record_api_call(
            Some(principal),
            "file.upload",
            &audit_params,
            err.code.as_str(),
        );
        let _ = write_control_response(&mut stream, &Response::err(req.id, err)).await;
        return Ok(());
    }

    let upload_id = generate_upload_id();
    let staging_dir = default_staging_dir();
    let staging_dir_create = staging_dir.clone();
    let upload_id_create = upload_id.clone();
    let filename_create = params.filename.clone();
    let create_res = tokio::task::spawn_blocking(move || {
        StagedPartGuard::create(&staging_dir_create, &upload_id_create, &filename_create)
    })
    .await
    .map_err(|e| io::Error::other(format!("upload staging task failed: {e}")))
    .and_then(|r| r);
    let mut part = match create_res {
        Ok(guard) => guard,
        Err(e) => {
            let err = RpcError::new(
                ErrorCode::Internal,
                format!("failed to create staged upload file: {e}"),
            );
            state.audit.record_api_call(
                Some(principal),
                "file.upload",
                &audit_params,
                err.code.as_str(),
            );
            let _ = write_control_response(&mut stream, &Response::err(req.id, err)).await;
            return Ok(());
        }
    };

    let ready = FileUploadReadyResult {
        upload_id,
        max_chunk_bytes: MAX_FILE_CHUNK_BYTES,
        accepts_zstd: true,
    };
    write_control_response(
        &mut stream,
        &Response::ok(req.id, serde_json::to_value(ready).expect("serializes")),
    )
    .await?;

    // Stream binary chunk frames (`0x09` raw / `0x0A` zstd) until `0x0B` end-of-file.
    let mut hasher = Sha256::new();
    let mut received: u64 = 0;
    let mut chunk_buf = Vec::with_capacity(64 * 1024);
    let max_wire_chunk = MAX_FILE_CHUNK_BYTES + 16 * 1024;

    loop {
        let frame_type =
            match read_upload_frame_async(&mut stream, &mut chunk_buf, max_wire_chunk).await {
                Ok(Some(ft)) => ft,
                Ok(None) => {
                    // Client disconnected before committing; `part` drops and removes `.part`.
                    return Ok(());
                }
                Err(e) => {
                    let err = RpcError::new(
                        ErrorCode::InvalidParams,
                        format!("malformed upload chunk frame: {e}"),
                    );
                    state.audit.record_api_call(
                        Some(principal),
                        "file.upload",
                        &audit_params,
                        err.code.as_str(),
                    );
                    let _ = write_control_response(&mut stream, &Response::err(req.id, err)).await;
                    return Ok(());
                }
            };

        match frame_type {
            FRAME_FILE_END => break,
            FRAME_FILE_CHUNK => {
                let next_total = received.saturating_add(chunk_buf.len() as u64);
                if next_total > params.size || next_total > DEFAULT_MAX_UPLOAD_BYTES {
                    let err = RpcError::new(
                        ErrorCode::LimitExceeded,
                        format!(
                            "streamed upload bytes ({next_total}) exceed declared size ({})",
                            params.size
                        ),
                    );
                    state.audit.record_api_call(
                        Some(principal),
                        "file.upload",
                        &audit_params,
                        err.code.as_str(),
                    );
                    let _ = write_control_response(&mut stream, &Response::err(req.id, err)).await;
                    return Ok(());
                }
                hasher.update(&chunk_buf);
                let data = chunk_buf.clone();
                let write_res = tokio::task::spawn_blocking(move || {
                    let res = part.write_all(&data);
                    (part, res)
                })
                .await;
                match write_res {
                    Ok((returned_part, Ok(()))) => part = returned_part,
                    Ok((_, Err(e))) => {
                        let err = RpcError::new(
                            ErrorCode::Internal,
                            format!("failed writing staged upload chunk: {e}"),
                        );
                        let _ =
                            write_control_response(&mut stream, &Response::err(req.id, err)).await;
                        return Ok(());
                    }
                    Err(e) => {
                        let err = RpcError::new(
                            ErrorCode::Internal,
                            format!("upload write task failed: {e}"),
                        );
                        let _ =
                            write_control_response(&mut stream, &Response::err(req.id, err)).await;
                        return Ok(());
                    }
                }
                received = next_total;
            }
            FRAME_FILE_CHUNK_ZSTD => {
                let raw = match decompress_frame_payload(&chunk_buf, MAX_FILE_CHUNK_BYTES) {
                    Ok(r) => r,
                    Err(e) => {
                        let err = RpcError::new(
                            ErrorCode::InvalidParams,
                            format!("failed decompressing zstd upload chunk: {e}"),
                        );
                        let _ =
                            write_control_response(&mut stream, &Response::err(req.id, err)).await;
                        return Ok(());
                    }
                };
                let next_total = received.saturating_add(raw.len() as u64);
                if next_total > params.size || next_total > DEFAULT_MAX_UPLOAD_BYTES {
                    let err = RpcError::new(
                        ErrorCode::LimitExceeded,
                        format!(
                            "streamed upload bytes ({next_total}) exceed declared size ({})",
                            params.size
                        ),
                    );
                    let _ = write_control_response(&mut stream, &Response::err(req.id, err)).await;
                    return Ok(());
                }
                hasher.update(&raw);
                let write_res = tokio::task::spawn_blocking(move || {
                    let res = part.write_all(&raw);
                    (part, res)
                })
                .await;
                match write_res {
                    Ok((returned_part, Ok(()))) => part = returned_part,
                    Ok((_, Err(e))) => {
                        let err = RpcError::new(
                            ErrorCode::Internal,
                            format!("failed writing staged upload chunk: {e}"),
                        );
                        let _ =
                            write_control_response(&mut stream, &Response::err(req.id, err)).await;
                        return Ok(());
                    }
                    Err(e) => {
                        let err = RpcError::new(
                            ErrorCode::Internal,
                            format!("upload write task failed: {e}"),
                        );
                        let _ =
                            write_control_response(&mut stream, &Response::err(req.id, err)).await;
                        return Ok(());
                    }
                }
                received = next_total;
            }
            other => {
                let err = RpcError::new(
                    ErrorCode::InvalidParams,
                    format!("unexpected binary frame type 0x{other:02x} during file.upload"),
                );
                let _ = write_control_response(&mut stream, &Response::err(req.id, err)).await;
                return Ok(());
            }
        }
    }

    if received != params.size {
        let err = RpcError::new(
            ErrorCode::InvalidParams,
            format!(
                "upload byte count mismatch: expected {}, received {}",
                params.size, received
            ),
        );
        state.audit.record_api_call(
            Some(principal),
            "file.upload",
            &audit_params,
            err.code.as_str(),
        );
        let _ = write_control_response(&mut stream, &Response::err(req.id, err)).await;
        return Ok(());
    }

    let actual_digest = hasher.finalize();
    let mut actual_hex = String::with_capacity(64);
    for b in actual_digest {
        use std::fmt::Write as _;
        let _ = write!(&mut actual_hex, "{b:02x}");
    }
    if actual_hex != params.sha256 {
        let err = RpcError::new(
            ErrorCode::InvalidParams,
            format!(
                "upload sha256 mismatch: expected {}, computed {}",
                params.sha256, actual_hex
            ),
        );
        state.audit.record_api_call(
            Some(principal),
            "file.upload",
            &audit_params,
            err.code.as_str(),
        );
        let _ = write_control_response(&mut stream, &Response::err(req.id, err)).await;
        return Ok(());
    }

    let commit_res = tokio::task::spawn_blocking(move || part.commit())
        .await
        .map_err(|e| io::Error::other(format!("upload commit task failed: {e}")))
        .and_then(|r| r);
    let final_path = match commit_res {
        Ok(p) => p,
        Err(e) => {
            let err = RpcError::new(
                ErrorCode::Internal,
                format!("failed committing staged upload: {e}"),
            );
            state.audit.record_api_call(
                Some(principal),
                "file.upload",
                &audit_params,
                err.code.as_str(),
            );
            let _ = write_control_response(&mut stream, &Response::err(req.id, err)).await;
            return Ok(());
        }
    };

    // Always trigger a non-blocking quota/TTL sweep post-commit (even if the
    // client disconnects before reading the final completion response).
    let dir_for_sweep = staging_dir;
    tokio::task::spawn_blocking(move || {
        let _ = sweep_staging_dir(
            &dir_for_sweep,
            DEFAULT_STAGING_TTL,
            DEFAULT_STAGING_QUOTA_BYTES,
        );
    });

    let path_str = final_path.to_string_lossy().into_owned();
    let audit_meta = serde_json::json!({
        "filename": params.filename,
        "size": received,
        "sha256": actual_hex,
        "block": params.block,
        "path": path_str,
    });
    state
        .audit
        .record_api_call(Some(principal), "file.upload", &audit_meta, "ok");

    let complete = FileUploadCompleteResult {
        path: path_str,
        bytes: received,
        sha256: actual_hex,
    };
    write_control_response(
        &mut stream,
        &Response::ok(req.id, serde_json::to_value(complete).expect("serializes")),
    )
    .await?;
    Ok(())
}

async fn read_upload_frame_async<R: AsyncRead + Unpin>(
    r: &mut R,
    buf: &mut Vec<u8>,
    max_payload: usize,
) -> io::Result<Option<u8>> {
    let mut header = [0u8; 4];
    match r.read_exact(&mut header).await {
        Ok(_) => {}
        Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => return Ok(None),
        Err(e) => return Err(e),
    }
    let total_len = u32::from_be_bytes(header) as usize;
    if total_len == 0 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "upload frame length must be >= 1",
        ));
    }
    let payload_len = total_len - 1;
    if payload_len > max_payload {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("upload chunk length {payload_len} exceeds limit {max_payload}"),
        ));
    }
    let mut ft = [0u8; 1];
    r.read_exact(&mut ft).await?;
    buf.clear();
    buf.reserve(payload_len.min(MAX_FRAME_INITIAL_RESERVE));
    if payload_len > 0 {
        r.take(payload_len as u64).read_to_end(buf).await?;
        if buf.len() != payload_len {
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "truncated upload frame payload",
            ));
        }
    }
    Ok(Some(ft[0]))
}

async fn handle_data_plane<S>(
    mut stream: S,
    req: Request,
    principal: Principal,
    state: Arc<ServerState>,
) -> io::Result<()>
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    let audit_params = req.params.clone();
    let params = match parse_params::<DataAttachParams>(req.params) {
        Ok(p) => p,
        Err(err) => {
            state.audit.record_api_call(
                Some(principal),
                "data.attach",
                &audit_params,
                err.code.as_str(),
            );
            let _ = write_control_response(&mut stream, &Response::err(req.id, err)).await;
            return Ok(());
        }
    };

    // Enforce persistent/TTL `read` capability on `data.attach` handshake (F4/F6);
    // single-use `once` grants may not open indefinite live streams.
    let rt = match state.block_runtime_for_data_attach(principal, params.block) {
        Ok(r) => r,
        Err(err) => {
            state.audit.record_api_call(
                Some(principal),
                "data.attach",
                &audit_params,
                err.code.as_str(),
            );
            let _ = write_control_response(&mut stream, &Response::err(req.id, err)).await;
            return Ok(());
        }
    };

    state
        .audit
        .record_api_call(Some(principal), "data.attach", &audit_params, "ok");

    // Subscribe BEFORE snapshotting so we never miss output emitted during
    // handshake; `last_seq` deduplicates any chunks already captured in `snapshot`.
    let mut output_rx = rt.subscribe_output();
    let (cols, rows) = rt.dims();
    let accept_zstd = params.accept_zstd;
    let remote_pacing = params.remote_pacing;

    let (initial_frame_type, initial_payload, mut last_seq, delta_resumed) = if let Some(req_seq) =
        params.last_seq
        && let Some((delta_chunks, cur_seq)) = rt.replay_since(req_seq)
    {
        let total_delta: usize = delta_chunks.iter().map(|c| c.len()).sum();
        let mut joined = Vec::with_capacity(total_delta);
        for c in delta_chunks {
            joined.extend_from_slice(&c);
        }
        if accept_zstd && joined.len() >= ZSTD_OUTPUT_THRESHOLD_BYTES {
            match compress_frame_payload(&joined) {
                Ok(z) if z.len() < joined.len() => (FRAME_PTY_OUTPUT_ZSTD, z, cur_seq, true),
                _ => (FRAME_PTY_OUTPUT, joined, cur_seq, true),
            }
        } else {
            (FRAME_PTY_OUTPUT, joined, cur_seq, true)
        }
    } else if accept_zstd {
        match rt.snapshot_vt_zstd_with_seq(false) {
            Ok((z, seq)) => (FRAME_VT_SNAPSHOT_ZSTD, z.to_vec(), seq, false),
            Err(_) => {
                let (snap, seq) = rt.snapshot_vt_with_seq();
                (FRAME_VT_SNAPSHOT, snap, seq, false)
            }
        }
    } else {
        let (snap, seq) = rt.snapshot_vt_with_seq();
        (FRAME_VT_SNAPSHOT, snap, seq, false)
    };

    let ack = Response::ok(
        req.id,
        serde_json::to_value(DataAttachResult {
            block: params.block,
            cols,
            rows,
            snapshot_seq: last_seq,
            delta_resumed,
        })
        .expect("serializes"),
    );
    write_control_response(&mut stream, &ack).await?;
    write_data_frame_async(&mut stream, initial_frame_type, &initial_payload).await?;

    let (mut reader, mut writer) = tokio::io::split(stream);
    let rt_in = Arc::clone(&rt);
    let rt_out = Arc::clone(&rt);
    let out_state = Arc::clone(&state);
    let block_id = params.block;

    // Server -> client: batched 0x01/0x06 PTY output frames with automatic 0x04/0x05
    // resync on broadcast lag, plus 0x07 viewport-only congestion pacing (<= 4 Hz)
    // when `remote_pacing` is active over slow WAN/cellular links.
    let out_task = tokio::spawn(async move {
        let mut batch: Vec<Bytes> = Vec::with_capacity(16);
        let mut last_viewport_resync: Option<Instant> = None;
        let mut congested = false;
        let mut cap_recheck = tokio::time::interval(DATA_ATTACH_CAP_RECHECK);
        cap_recheck.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);

        let send_resync = |rt_out: &Arc<crate::pty::BlockRuntime>,
                           use_viewport: bool,
                           accept_zstd: bool|
         -> (u8, Vec<u8>, u64) {
            if use_viewport {
                if accept_zstd && let Ok((z, seq)) = rt_out.snapshot_viewport_zstd_with_seq() {
                    return (FRAME_VT_VIEWPORT_ZSTD, z.to_vec(), seq);
                }
                let (raw, seq) = rt_out.snapshot_viewport_vt_with_seq();
                return (FRAME_VT_SNAPSHOT, raw, seq);
            }
            if accept_zstd && let Ok((z, seq)) = rt_out.snapshot_vt_zstd_with_seq(true) {
                return (FRAME_VT_SNAPSHOT_ZSTD, z.to_vec(), seq);
            }
            let (raw, seq) = rt_out.snapshot_resync_vt_with_seq();
            (FRAME_VT_SNAPSHOT, raw, seq)
        };

        loop {
            let recv_res = if principal != Principal::Owner {
                tokio::select! {
                    _ = cap_recheck.tick() => {
                        if !out_state.can_read_block(principal, block_id) {
                            break;
                        }
                        continue;
                    }
                    res = output_rx.recv() => res,
                }
            } else {
                output_rx.recv().await
            };
            if principal != Principal::Owner && !out_state.can_read_block(principal, block_id) {
                break;
            }
            let first = match recv_res {
                Ok((seq, chunk)) => {
                    if seq <= last_seq {
                        continue;
                    }
                    last_seq = seq;
                    chunk
                }
                Err(broadcast::error::RecvError::Lagged(_)) => {
                    if remote_pacing {
                        if let Some(prev) = last_viewport_resync {
                            let elapsed = prev.elapsed();
                            if elapsed < REMOTE_PACING_VIEWPORT_COOLDOWN {
                                tokio::time::sleep(REMOTE_PACING_VIEWPORT_COOLDOWN - elapsed).await;
                            }
                        }
                        while let Ok((s, _)) = output_rx.try_recv() {
                            last_seq = last_seq.max(s);
                        }
                        last_viewport_resync = Some(Instant::now());
                    }
                    let (ft, payload, snap_seq) = send_resync(&rt_out, remote_pacing, accept_zstd);
                    last_seq = snap_seq;
                    if write_data_frame_async(&mut writer, ft, &payload)
                        .await
                        .is_err()
                    {
                        break;
                    }
                    continue;
                }
                Err(broadcast::error::RecvError::Closed) => break,
            };
            batch.clear();
            let mut total_len = first.len();
            batch.push(first);
            let mut lagged_in_batch = false;

            while total_len < DATA_BATCH_MAX_BYTES {
                match output_rx.try_recv() {
                    Ok((seq, chunk)) => {
                        if seq <= last_seq {
                            continue;
                        }
                        last_seq = seq;
                        total_len += chunk.len();
                        batch.push(chunk);
                    }
                    Err(broadcast::error::TryRecvError::Lagged(_)) => {
                        lagged_in_batch = true;
                        break;
                    }
                    Err(broadcast::error::TryRecvError::Empty)
                    | Err(broadcast::error::TryRecvError::Closed) => break,
                }
            }

            let over_pacing_budget =
                remote_pacing && (congested || total_len > REMOTE_PACING_LAG_BYTES);
            if lagged_in_batch || over_pacing_budget {
                if remote_pacing {
                    if let Some(prev) = last_viewport_resync {
                        let elapsed = prev.elapsed();
                        if elapsed < REMOTE_PACING_VIEWPORT_COOLDOWN {
                            tokio::time::sleep(REMOTE_PACING_VIEWPORT_COOLDOWN - elapsed).await;
                        }
                    }
                    // Drain any chunks queued during cooldown so snapshot reflects latest state.
                    loop {
                        match output_rx.try_recv() {
                            Ok((s, _)) => last_seq = last_seq.max(s),
                            Err(broadcast::error::TryRecvError::Lagged(_)) => continue,
                            Err(_) => break,
                        }
                    }
                    last_viewport_resync = Some(Instant::now());
                }
                let (ft, payload, snap_seq) = send_resync(&rt_out, remote_pacing, accept_zstd);
                last_seq = snap_seq;
                let started = Instant::now();
                if write_data_frame_async(&mut writer, ft, &payload)
                    .await
                    .is_err()
                {
                    break;
                }
                congested = remote_pacing && started.elapsed() >= REMOTE_PACING_STALL_THRESHOLD;
                continue;
            }

            let started = Instant::now();
            if accept_zstd && total_len >= ZSTD_OUTPUT_THRESHOLD_BYTES {
                let mut joined = Vec::with_capacity(total_len);
                for chunk in &batch {
                    joined.extend_from_slice(chunk);
                }
                let write_res = match compress_frame_payload(&joined) {
                    Ok(z) if z.len() < joined.len() => {
                        write_data_frame_async(&mut writer, FRAME_PTY_OUTPUT_ZSTD, &z).await
                    }
                    _ => write_data_frame_async(&mut writer, FRAME_PTY_OUTPUT, &joined).await,
                };
                if write_res.is_err() {
                    break;
                }
            } else {
                let Ok(header) = encode_data_header(FRAME_PTY_OUTPUT, total_len) else {
                    break;
                };
                if writer.write_all(&header).await.is_err() {
                    break;
                }
                let mut failed = false;
                for chunk in &batch {
                    if writer.write_all(chunk).await.is_err() {
                        failed = true;
                        break;
                    }
                }
                if failed {
                    break;
                }
            }
            if remote_pacing {
                congested = started.elapsed() >= REMOTE_PACING_STALL_THRESHOLD;
            }
        }
    });

    // Client -> server: 0x02 input and 0x03 resize frames (require `input` capability!).
    // Interactive data-plane keystrokes are intentionally NOT logged as `input` audit events.
    // Drive `out_task` and the reader loop together with an abort-on-drop guard so invalid
    // frames or early `out_task` exit (revocation/close) never leak tasks or `BlockRuntime`.
    let mut out_guard = AbortOnDrop(Some(out_task));
    let mut in_buf = Vec::with_capacity(4096);
    loop {
        let frame_res = tokio::select! {
            _ = out_guard.0.as_mut().expect("out_task active") => {
                out_guard.0 = None;
                break;
            }
            res = read_data_frame_async(&mut reader, &mut in_buf) => res,
        };
        let Some(frame_type) = frame_res? else {
            break;
        };
        match frame_type {
            FRAME_INPUT => {
                if state.can_input_block(principal, block_id) {
                    let _ = rt_in.write_raw_async(in_buf.clone()).await;
                }
            }
            FRAME_RESIZE => {
                if state.can_input_block(principal, block_id)
                    && let Ok(r) = ResizePayload::decode(&in_buf)
                {
                    let cell_px = match (r.cell_width_px, r.cell_height_px) {
                        (Some(cw), Some(ch)) => Some((u32::from(cw), u32::from(ch))),
                        _ => None,
                    };
                    let _ = rt_in.resize(r.cols, r.rows, cell_px);
                }
            }
            _ => {}
        }
    }

    drop(out_guard);
    Ok(())
}

async fn dispatch_rpc(
    req: Request,
    principal: Principal,
    uid: u32,
    state: &Arc<ServerState>,
) -> Response {
    let id = req.id;

    // Strict allowlist for scoped approve-only delegate tokens (F6).
    if matches!(principal, Principal::ApproveDelegate(_))
        && !matches!(
            req.method.as_str(),
            "server.version"
                | "server.whoami"
                | "help.all"
                | "permission.list"
                | "permission.resolve"
        )
    {
        return Response::err(
            id,
            RpcError::new(
                ErrorCode::PermissionDenied,
                format!(
                    "approve delegate token is not permitted to call `{}`",
                    req.method
                ),
            ),
        );
    }

    let res: Result<Value, RpcError> = match req.method.as_str() {
        "server.version" => to_val(ServerVersionResult {
            version: env!("CARGO_PKG_VERSION").to_owned(),
            protocol_version: PROTOCOL_VERSION,
            pid: std::process::id(),
            audit_session_id: Some(state.audit.session_id().to_owned()),
            os: Some(std::env::consts::OS.to_owned()),
            arch: Some(std::env::consts::ARCH.to_owned()),
            sandbox_backend: Some(if cfg!(target_os = "macos") {
                "seatbelt".to_owned()
            } else {
                "none".to_owned()
            }),
            quic_supported: Some(true),
            linger_enabled: detect_linux_linger(),
        }),
        "server.whoami" => to_val(ServerWhoamiResult {
            principal: principal.to_info(),
            uid,
        }),
        "server.stop" => {
            if principal != Principal::Owner {
                Err(RpcError::new(
                    ErrorCode::PermissionDenied,
                    "server.stop is only permitted on owner.sock",
                ))
            } else {
                let params: ServerStopParams = if req.params.is_null() {
                    ServerStopParams::default()
                } else {
                    serde_json::from_value(req.params).unwrap_or_default()
                };
                state.set_discard_snapshot_on_stop(params.discard);
                to_val(ServerStopResult { stopped: true })
            }
        }
        "server.snapshot" => {
            if principal != Principal::Owner {
                Err(RpcError::new(
                    ErrorCode::PermissionDenied,
                    "server.snapshot is only permitted on owner.sock",
                ))
            } else {
                let st = Arc::clone(state);
                match tokio::task::spawn_blocking(move || st.save_snapshot_now(true, false)).await {
                    Ok(Ok(stats)) => to_val(ServerSnapshotResult {
                        path: stats.path.to_string_lossy().into_owned(),
                        sessions: stats.sessions,
                        windows: stats.windows,
                        blocks: stats.blocks,
                        vt_bytes: stats.vt_bytes,
                    }),
                    Ok(Err(e)) => Err(RpcError::new(
                        ErrorCode::Internal,
                        format!("failed to save snapshot: {e}"),
                    )),
                    Err(e) => Err(RpcError::new(
                        ErrorCode::Internal,
                        format!("snapshot task failed: {e}"),
                    )),
                }
            }
        }
        "help.all" => to_val(HelpAllResult {
            methods: all_method_docs(),
        }),
        "session.create" => parse_params::<SessionCreateParams>(req.params)
            .and_then(|p| state.session_create(principal, p))
            .and_then(to_val),
        "session.list" => to_val(state.session_list(principal)),
        "session.view" => parse_params::<SessionViewParams>(req.params)
            .and_then(|p| state.session_view(principal, p.session))
            .and_then(to_val),
        "session.destroy" => match parse_params::<SessionDestroyParams>(req.params) {
            Ok(p) => {
                let st = Arc::clone(state);
                tokio::task::spawn_blocking(move || st.session_destroy(principal, p.session))
                    .await
                    .map_err(|e| RpcError::new(ErrorCode::Internal, format!("task failed: {e}")))
                    .and_then(|r| r)
                    .and_then(|destroyed| to_val(SessionDestroyResult { destroyed }))
            }
            Err(e) => Err(e),
        },
        "session.set_label" => parse_params::<SessionSetLabelParams>(req.params)
            .and_then(|p| state.session_set_label(principal, p))
            .and_then(to_val),
        "window.set_label" => parse_params::<WindowSetLabelParams>(req.params)
            .and_then(|p| state.window_set_label(principal, p))
            .and_then(to_val),
        "session.new_window" => parse_params::<SessionNewWindowParams>(req.params)
            .and_then(|p| state.session_new_window(principal, p))
            .and_then(to_val),
        "session.new_split" => parse_params::<SessionNewSplitParams>(req.params)
            .and_then(|p| state.session_new_split(principal, p))
            .and_then(to_val),
        "session.close_window" => match parse_params::<SessionCloseWindowParams>(req.params) {
            Ok(p) => {
                let st = Arc::clone(state);
                tokio::task::spawn_blocking(move || {
                    st.session_close_window(principal, p.session, p.window)
                })
                .await
                .map_err(|e| RpcError::new(ErrorCode::Internal, format!("task failed: {e}")))
                .and_then(|r| r)
                .and_then(to_val)
            }
            Err(e) => Err(e),
        },
        "session.focus_block" => parse_params::<SessionFocusBlockParams>(req.params)
            .and_then(|p| state.session_focus_block(principal, p.block))
            .and_then(to_val),
        "session.focus_direction" => parse_params::<SessionFocusDirectionParams>(req.params)
            .and_then(|p| {
                state.session_focus_direction(principal, p.session, p.window, p.direction)
            })
            .and_then(to_val),
        "session.zoom_block" => parse_params::<SessionZoomBlockParams>(req.params)
            .and_then(|p| state.session_zoom_block(principal, p))
            .and_then(to_val),
        "session.resize_pane" => parse_params::<SessionResizePaneParams>(req.params)
            .and_then(|p| state.session_resize_pane(principal, p))
            .and_then(to_val),
        "session.swap_blocks" => parse_params::<SessionSwapBlocksParams>(req.params)
            .and_then(|p| state.session_swap_blocks(principal, p))
            .and_then(to_val),
        "session.reorder" => parse_params::<SessionReorderParams>(req.params)
            .and_then(|p| state.session_reorder(principal, p))
            .and_then(to_val),
        "window.move" => parse_params::<WindowMoveParams>(req.params)
            .and_then(|p| state.window_move(principal, p))
            .and_then(to_val),
        "block.close" => match parse_params::<BlockCloseParams>(req.params) {
            Ok(p) => {
                let st = Arc::clone(state);
                tokio::task::spawn_blocking(move || st.block_close(principal, p.block))
                    .await
                    .map_err(|e| RpcError::new(ErrorCode::Internal, format!("task failed: {e}")))
                    .and_then(|r| r)
                    .and_then(to_val)
            }
            Err(e) => Err(e),
        },
        "block.input" => match parse_params::<BlockInputParams>(req.params) {
            Ok(p) => state.block_input_async(principal, p).await.and_then(to_val),
            Err(e) => Err(e),
        },
        "block.capture" => parse_params::<BlockCaptureParams>(req.params)
            .and_then(|p| state.block_capture(principal, p))
            .and_then(to_val),
        "block.wait" => match parse_params::<BlockWaitParams>(req.params) {
            Ok(p) => wait_for_block(state, principal, p.block, p.timeout_ms)
                .await
                .and_then(to_val),
            Err(e) => Err(e),
        },
        "block.set_label" => parse_params::<BlockSetLabelParams>(req.params)
            .and_then(|p| state.block_set_label(principal, p))
            .and_then(to_val),
        "block.respawn" => match parse_params::<BlockRespawnParams>(req.params) {
            Ok(p) => {
                let st = Arc::clone(state);
                tokio::task::spawn_blocking(move || st.block_respawn(principal, p))
                    .await
                    .map_err(|e| RpcError::new(ErrorCode::Internal, format!("task failed: {e}")))
                    .and_then(|r| r)
                    .and_then(to_val)
            }
            Err(e) => Err(e),
        },
        "block.report_status" => parse_params::<BlockReportStatusParams>(req.params)
            .and_then(|p| state.block_report_status(principal, p))
            .and_then(to_val),
        "grant.add" => parse_params::<GrantModifyParams>(req.params)
            .and_then(|p| state.grant_add(principal, p))
            .and_then(to_val),
        "grant.remove" => parse_params::<GrantModifyParams>(req.params)
            .and_then(|p| state.grant_remove(principal, p))
            .and_then(to_val),
        "grant.list" => parse_params::<GrantListParams>(req.params)
            .and_then(|p| state.grant_list(principal, p))
            .and_then(to_val),
        "permission.request" => match parse_params::<PermissionRequestParams>(req.params) {
            Ok(p) => match state.permission_request(principal, p) {
                Ok((view, Some(rx), wait_ms)) => {
                    to_val(wait_for_permission_view(view, rx, wait_ms).await)
                }
                Ok((view, None, _)) => to_val(view),
                Err(e) => Err(e),
            },
            Err(e) => Err(e),
        },
        "permission.wait" => match parse_params::<PermissionWaitParams>(req.params) {
            Ok(p) => match state.permission_wait(principal, p) {
                Ok((view, Some(rx), wait_ms)) => {
                    to_val(wait_for_permission_view(view, rx, wait_ms).await)
                }
                Ok((view, None, _)) => to_val(view),
                Err(e) => Err(e),
            },
            Err(e) => Err(e),
        },
        "permission.cancel" => parse_params::<PermissionCancelParams>(req.params)
            .and_then(|p| state.permission_cancel(principal, p))
            .and_then(to_val),
        "permission.list" => parse_params::<PermissionListParams>(req.params)
            .and_then(|p| state.permission_list(principal, p))
            .and_then(to_val),
        "permission.resolve" => parse_params::<PermissionResolveParams>(req.params)
            .and_then(|p| state.permission_resolve(principal, p))
            .and_then(to_val),
        "permission.mark_consumed" => parse_params::<PermissionMarkConsumedParams>(req.params)
            .and_then(|p| state.permission_mark_consumed(principal, p))
            .and_then(to_val),
        "permission.my_permissions" => parse_params::<PermissionMyPermissionsParams>(req.params)
            .and_then(|p| state.permission_my_permissions(principal, p))
            .and_then(to_val),
        "permission.issue_delegate_token" => {
            parse_params::<PermissionIssueDelegateTokenParams>(req.params)
                .and_then(|p| state.permission_issue_delegate_token(principal, p))
                .and_then(to_val)
        }
        "host.list" => {
            if principal != Principal::Owner {
                Err(RpcError::new(
                    ErrorCode::PermissionDenied,
                    "host.list is only permitted on owner.sock",
                ))
            } else {
                to_val(state.remote_hub.host_list().await)
            }
        }
        "host.add" => {
            if principal != Principal::Owner {
                Err(RpcError::new(
                    ErrorCode::PermissionDenied,
                    "host.add is only permitted on owner.sock",
                ))
            } else {
                match parse_params::<HostAddParams>(req.params) {
                    Ok(p) => state.remote_hub.host_add(p).await.and_then(to_val),
                    Err(e) => Err(e),
                }
            }
        }
        "host.remove" => {
            if principal != Principal::Owner {
                Err(RpcError::new(
                    ErrorCode::PermissionDenied,
                    "host.remove is only permitted on owner.sock",
                ))
            } else {
                match parse_params::<HostRemoveParams>(req.params) {
                    Ok(p) => state.remote_hub.host_remove(p).await.and_then(to_val),
                    Err(e) => Err(e),
                }
            }
        }
        "host.connect" => {
            if principal != Principal::Owner {
                Err(RpcError::new(
                    ErrorCode::PermissionDenied,
                    "host.connect is only permitted on owner.sock",
                ))
            } else {
                match parse_params::<HostTargetParams>(req.params) {
                    Ok(p) => state
                        .remote_hub
                        .connect_host(&p.host)
                        .await
                        .and_then(to_val),
                    Err(e) => Err(e),
                }
            }
        }
        "host.disconnect" => {
            if principal != Principal::Owner {
                Err(RpcError::new(
                    ErrorCode::PermissionDenied,
                    "host.disconnect is only permitted on owner.sock",
                ))
            } else {
                match parse_params::<HostTargetParams>(req.params) {
                    Ok(p) => state
                        .remote_hub
                        .disconnect_host(&p.host)
                        .await
                        .and_then(to_val),
                    Err(e) => Err(e),
                }
            }
        }
        "host.probe" => {
            if principal != Principal::Owner {
                Err(RpcError::new(
                    ErrorCode::PermissionDenied,
                    "host.probe is only permitted on owner.sock",
                ))
            } else {
                match parse_params::<HostTargetParams>(req.params) {
                    Ok(p) => state.remote_hub.probe_host(&p.host).await.and_then(to_val),
                    Err(e) => Err(e),
                }
            }
        }
        "host.doctor" => {
            if principal != Principal::Owner {
                Err(RpcError::new(
                    ErrorCode::PermissionDenied,
                    "host.doctor is only permitted on owner.sock",
                ))
            } else {
                match parse_params::<HostTargetParams>(req.params) {
                    Ok(p) => state.remote_hub.host_doctor(&p.host).await.and_then(to_val),
                    Err(e) => Err(e),
                }
            }
        }
        "host.upgrade" => {
            if principal != Principal::Owner {
                Err(RpcError::new(
                    ErrorCode::PermissionDenied,
                    "host.upgrade is only permitted on owner.sock",
                ))
            } else {
                match parse_params::<HostUpgradeParams>(req.params) {
                    Ok(p) => state.remote_hub.host_upgrade(&p).await.and_then(to_val),
                    Err(e) => Err(e),
                }
            }
        }
        "host.sessions" => {
            if principal != Principal::Owner {
                Err(RpcError::new(
                    ErrorCode::PermissionDenied,
                    "host.sessions is only permitted on owner.sock",
                ))
            } else {
                match parse_params::<HostSessionsParams>(req.params) {
                    Ok(p) => {
                        let local = p
                            .include_local
                            .then(|| state.session_list(principal).sessions);
                        to_val(state.remote_hub.host_sessions(&p, local).await)
                    }
                    Err(e) => Err(e),
                }
            }
        }
        "remote.issue_ticket" => {
            if principal != Principal::Owner {
                Err(RpcError::new(
                    ErrorCode::PermissionDenied,
                    "remote.issue_ticket is only permitted on owner.sock",
                ))
            } else {
                match parse_params::<RemoteIssueTicketParams>(req.params) {
                    Ok(p) => state
                        .quic_server
                        .issue_ticket(Arc::clone(state), p.quic_port, p.ttl_secs)
                        .map_err(|e| RpcError::new(ErrorCode::Internal, e))
                        .and_then(to_val),
                    Err(e) => Err(e),
                }
            }
        }
        "remote.revoke_all" => {
            if principal != Principal::Owner {
                Err(RpcError::new(
                    ErrorCode::PermissionDenied,
                    "remote.revoke_all is only permitted on owner.sock",
                ))
            } else {
                to_val(state.quic_server.revoke_all())
            }
        }
        other => Err(RpcError::new(
            ErrorCode::MethodNotFound,
            format!("unknown method `{other}`"),
        )),
    };

    match res {
        Ok(val) => Response::ok(id, val),
        Err(err) => Response::err(id, err),
    }
}

async fn wait_for_permission_view(
    initial: PermissionRequestView,
    mut rx: tokio::sync::watch::Receiver<PermissionRequestView>,
    wait_ms: u64,
) -> PermissionRequestView {
    if initial.status.is_terminal() {
        return initial;
    }
    {
        let cur = rx.borrow().clone();
        if cur.status.is_terminal() {
            return cur;
        }
    }
    let rx_fallback = rx.clone();
    let wait_fut = async move {
        loop {
            if rx.changed().await.is_err() {
                return rx.borrow().clone();
            }
            let cur = rx.borrow().clone();
            if cur.status.is_terminal() {
                return cur;
            }
        }
    };
    match tokio::time::timeout(Duration::from_millis(wait_ms.max(1)), wait_fut).await {
        Ok(view) => view,
        Err(_) => rx_fallback.borrow().clone(),
    }
}

async fn wait_for_block(
    state: &ServerState,
    principal: Principal,
    block_id: BlockId,
    timeout_ms: Option<u64>,
) -> Result<BlockWaitResult, RpcError> {
    let mut rx = state.block_exit_watcher(principal, block_id)?;
    let current = *rx.borrow();
    if current.exited {
        return Ok(BlockWaitResult {
            block: block_id,
            exited: true,
            exit_code: current.exit_code,
            timed_out: false,
        });
    }

    let wait_fut = async move {
        loop {
            if rx.changed().await.is_err() {
                let st = *rx.borrow();
                return BlockWaitResult {
                    block: block_id,
                    exited: true,
                    exit_code: st.exit_code,
                    timed_out: false,
                };
            }
            let st = *rx.borrow();
            if st.exited {
                return BlockWaitResult {
                    block: block_id,
                    exited: true,
                    exit_code: st.exit_code,
                    timed_out: false,
                };
            }
        }
    };

    match timeout_ms {
        Some(ms) => match tokio::time::timeout(Duration::from_millis(ms), wait_fut).await {
            Ok(res) => Ok(res),
            Err(_) => Ok(BlockWaitResult {
                block: block_id,
                exited: false,
                exit_code: None,
                timed_out: true,
            }),
        },
        None => Ok(wait_fut.await),
    }
}

fn parse_params<T: DeserializeOwned>(params: Value) -> Result<T, RpcError> {
    let normalized = if params.is_null() {
        Value::Object(serde_json::Map::new())
    } else {
        params
    };
    serde_json::from_value(normalized)
        .map_err(|e| RpcError::new(ErrorCode::InvalidParams, e.to_string()))
}

fn to_val<T: serde::Serialize>(value: T) -> Result<Value, RpcError> {
    serde_json::to_value(value).map_err(|e| RpcError::new(ErrorCode::Internal, e.to_string()))
}

async fn send_json<T: serde::Serialize>(tx: &mpsc::Sender<Vec<u8>>, msg: &T) -> Result<(), ()> {
    let bytes = serde_json::to_vec(msg).map_err(|_| ())?;
    if bytes.len() > MAX_CONTROL_FRAME_BYTES {
        return Err(());
    }
    tx.send(bytes).await.map_err(|_| ())
}

async fn read_control_request<R: AsyncReadExt + Unpin>(
    reader: &mut R,
    buf: &mut Vec<u8>,
) -> io::Result<Option<Request>> {
    let mut header = [0u8; 4];
    match reader.read_exact(&mut header).await {
        Ok(_) => {}
        Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => return Ok(None),
        Err(e) => return Err(e),
    }
    let len = u32::from_be_bytes(header) as usize;
    if len > MAX_CONTROL_FRAME_BYTES {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("control frame size {len} exceeds max {MAX_CONTROL_FRAME_BYTES}"),
        ));
    }
    buf.clear();
    buf.reserve(len.min(MAX_FRAME_INITIAL_RESERVE));
    reader.take(len as u64).read_to_end(buf).await?;
    if buf.len() != len {
        return Err(io::Error::new(
            io::ErrorKind::UnexpectedEof,
            "truncated control frame payload",
        ));
    }
    let req =
        serde_json::from_slice(buf).map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))?;
    Ok(Some(req))
}

async fn write_control_response<W: AsyncWriteExt + Unpin>(
    writer: &mut W,
    resp: &Response,
) -> io::Result<()> {
    let bytes = serde_json::to_vec(resp).map_err(io::Error::other)?;
    if bytes.len() > MAX_CONTROL_FRAME_BYTES {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!(
                "control response size {} exceeds max {MAX_CONTROL_FRAME_BYTES}",
                bytes.len()
            ),
        ));
    }
    let header = (bytes.len() as u32).to_be_bytes();
    writer.write_all(&header).await?;
    writer.write_all(&bytes).await?;
    Ok(())
}

async fn write_data_frame_async<W: AsyncWriteExt + Unpin>(
    writer: &mut W,
    frame_type: u8,
    payload: &[u8],
) -> io::Result<()> {
    let header = encode_data_header(frame_type, payload.len())?;
    writer.write_all(&header).await?;
    if !payload.is_empty() {
        writer.write_all(payload).await?;
    }
    Ok(())
}

async fn read_data_frame_async<R: AsyncReadExt + Unpin>(
    reader: &mut R,
    buf: &mut Vec<u8>,
) -> io::Result<Option<u8>> {
    let mut header = [0u8; 5];
    match reader.read_exact(&mut header[..4]).await {
        Ok(_) => {}
        Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => return Ok(None),
        Err(e) => return Err(e),
    }
    let total_len = u32::from_be_bytes([header[0], header[1], header[2], header[3]]) as usize;
    if total_len == 0 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "data frame length must be >= 1",
        ));
    }
    let payload_len = total_len - 1;
    if payload_len > MAX_DATA_FRAME_BYTES {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("data frame size {payload_len} exceeds max {MAX_DATA_FRAME_BYTES}"),
        ));
    }
    reader.read_exact(&mut header[4..5]).await?;
    buf.clear();
    buf.reserve(payload_len.min(MAX_FRAME_INITIAL_RESERVE));
    if payload_len > 0 {
        reader.take(payload_len as u64).read_to_end(buf).await?;
        if buf.len() != payload_len {
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "truncated data frame payload",
            ));
        }
    }
    Ok(Some(header[4]))
}

/// Returns `Some(true|false)` on Linux indicating whether `systemd-logind`
/// user lingering is enabled for the current user, and `None` on non-Linux OSes.
pub fn detect_linux_linger() -> Option<bool> {
    #[cfg(target_os = "linux")]
    {
        if !Path::new("/run/systemd/system").exists() {
            return None;
        }
        let user = std::env::var("USER").ok().filter(|u| !u.is_empty())?;
        Some(Path::new("/var/lib/systemd/linger").join(user).exists())
    }
    #[cfg(not(target_os = "linux"))]
    {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unlink_if_matches_removes_own_file_and_spares_replaced_inode() {
        let dir = std::env::temp_dir().join(format!("aimd-sock-id-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();

        let path = dir.join("owner.sock");
        fs::write(&path, "old").unwrap();
        let old_id = SocketFileIdentity::from_path(&path).unwrap();

        // Replace via rename from a fresh file so the new path gets a distinct inode.
        let replacement = dir.join("owner.sock.new");
        fs::write(&replacement, "new").unwrap();
        fs::rename(&replacement, &path).unwrap();
        let new_id = SocketFileIdentity::from_path(&path).unwrap();
        assert_ne!(old_id, new_id);

        // Old daemon shutdown must NOT unlink the replacement daemon's file.
        assert!(!unlink_if_matches(&path, old_id).unwrap());
        assert_eq!(fs::read_to_string(&path).unwrap(), "new");

        // New daemon shutdown with matching identity DOES unlink it.
        assert!(unlink_if_matches(&path, new_id).unwrap());
        assert!(!path.exists());

        // Second unlink is a clean no-op.
        assert!(!unlink_if_matches(&path, new_id).unwrap());

        fs::remove_dir_all(&dir).unwrap();
    }
}
