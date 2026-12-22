//! Transparent Local-Hub Stream Splicer for remote `data.attach`.
//!
//! Keeps the local client's `owner.sock` binary data stream open across
//! transient remote network drops:
//! - Buffers up to 4 KiB of outbound `0x02` keystrokes while `Reconnecting`
//! - Coalesces `0x03` resize frames (replaying only the latest size on reconnect)
//! - Tracks exact `last_seq` when unambiguous (before paced/batched output) and
//!   falls back cleanly to a zstd `0x05` VT snapshot resync otherwise
//! - Emits optional `0x08 FRAME_LINK_STATUS` JSON frames when negotiated.

use std::{io, sync::Arc, time::Duration};

use nd7_proto::{
    control::{ErrorCode, Request, Response, RpcError},
    data::{
        FRAME_INPUT, FRAME_LINK_STATUS, FRAME_PTY_OUTPUT, FRAME_PTY_OUTPUT_ZSTD, FRAME_RESIZE,
        FRAME_VT_SNAPSHOT, FRAME_VT_SNAPSHOT_ZSTD, FRAME_VT_VIEWPORT_ZSTD, LinkStatusPayload,
        MAX_DATA_FRAME_BYTES, ResizePayload, decompress_frame_payload, encode_data_header,
    },
    methods::{DataAttachParams, DataAttachResult, HostTransportKind},
};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    sync::mpsc,
};

use super::RemoteHub;

const INPUT_BUFFER_MAX_BYTES: usize = 4096;
const RECONNECT_POLL_INTERVAL: Duration = Duration::from_millis(150);
const RECONNECT_MAX_DURATION: Duration = Duration::from_secs(60);
const MAX_FRAME_INITIAL_RESERVE: usize = 64 * 1024;

enum ClientEvent {
    Input(Vec<u8>),
    Resize(Vec<u8>),
    Closed,
}

struct AbortOnDrop(tokio::task::JoinHandle<()>);

impl Drop for AbortOnDrop {
    fn drop(&mut self) {
        self.0.abort();
    }
}

/// Proxies a `data.attach` stream for a remote `host` through [`RemoteHub`],
/// transparently splicing reconnects into the existing local `stream`.
pub async fn proxy_remote_data_attach<S>(
    mut local_stream: S,
    host: String,
    req: Request,
    hub: Arc<RemoteHub>,
) -> io::Result<()>
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    let params: DataAttachParams = match serde_json::from_value(req.params.clone()) {
        Ok(p) => p,
        Err(e) => {
            let err = RpcError::new(ErrorCode::InvalidParams, format!("invalid params: {e}"));
            let _ = write_control_response(&mut local_stream, &Response::err(req.id, err)).await;
            return Ok(());
        }
    };

    let client_accepts_zstd = params.accept_zstd;
    let client_accepts_link_status = params.accept_link_status;

    // 1. Open initial remote data.attach stream (always using zstd + remote_pacing over WAN).
    let (mut remote_stream, mut stream_gen, initial_ack, initial_ft, initial_payload) =
        match open_remote_attach(&hub, &host, &params, params.last_seq).await {
            Ok(ok) => ok,
            Err(err) => {
                let _ =
                    write_control_response(&mut local_stream, &Response::err(req.id, err)).await;
                return Ok(());
            }
        };

    // Keep the host marked active so the ad-hoc idle reaper never tears down
    // the transport while this spliced terminal pane stream is open.
    let _active_stream_guard = hub.acquire_active_stream_guard(&host).await;

    let mut tracked_seq = Some(initial_ack.snapshot_seq);

    // 2. Forward the `data.attach` ack and initial snapshot/delta to the local client.
    let ack_resp = Response::ok(
        req.id,
        serde_json::to_value(&initial_ack).expect("serializes"),
    );
    write_control_response(&mut local_stream, &ack_resp).await?;
    write_adapted_frame(
        &mut local_stream,
        initial_ft,
        &initial_payload,
        client_accepts_zstd,
    )
    .await?;

    let (local_reader, mut local_writer) = tokio::io::split(local_stream);
    let (client_tx, mut client_rx) = mpsc::channel::<ClientEvent>(64);
    let _local_read_guard = spawn_local_reader(local_reader, client_tx);

    let mut pending_input: Vec<u8> = Vec::new();
    let mut latest_resize: Option<Vec<u8>> = None;

    'outer: loop {
        // Pump bidirectional frames while this remote stream is healthy.
        let stream_broken = pump_remote_stream(
            &mut local_writer,
            &mut client_rx,
            remote_stream,
            client_accepts_zstd,
            &mut tracked_seq,
            &mut pending_input,
            &mut latest_resize,
        )
        .await;

        if !stream_broken {
            break 'outer;
        }

        // Remote stream dropped: keep local client open, buffer typing, and splice on recovery!
        let mut attempt = 0u32;
        let reconnect_deadline = tokio::time::Instant::now() + RECONNECT_MAX_DURATION;
        hub.trigger_reconnect(&host, Some(stream_gen)).await;

        loop {
            if tokio::time::Instant::now() >= reconnect_deadline {
                break 'outer;
            }
            attempt = attempt.saturating_add(1);
            if client_accepts_link_status {
                let status = LinkStatusPayload {
                    state: "reconnecting".to_owned(),
                    host: Some(host.clone()),
                    transport: None,
                    rtt_ms: None,
                    attempt,
                    message: Some("remote link interrupted; splicing reconnect".to_owned()),
                };
                if let Ok(json) = serde_json::to_vec(&status)
                    && write_data_frame_async(&mut local_writer, FRAME_LINK_STATUS, &json)
                        .await
                        .is_err()
                {
                    break 'outer;
                }
            }

            // On attempt #1 try immediate Tier-2 Zero-SSH resume (5 ms delay);
            // on subsequent attempts drain client typing/resizes during the backoff window.
            let wait_ms = if attempt == 1 {
                5
            } else {
                RECONNECT_POLL_INTERVAL.as_millis() as u64
            };
            let wait_until = (tokio::time::Instant::now() + Duration::from_millis(wait_ms))
                .min(reconnect_deadline);
            loop {
                tokio::select! {
                    ev = client_rx.recv() => {
                        match ev {
                            Some(ClientEvent::Input(bytes)) => {
                                // Ctrl-C (0x03) discards stale buffered typing.
                                if bytes.contains(&0x03) {
                                    pending_input.clear();
                                }
                                buffer_input(&mut pending_input, &bytes);
                            }
                            Some(ClientEvent::Resize(bytes)) => {
                                if ResizePayload::decode(&bytes).is_ok() {
                                    latest_resize = Some(bytes);
                                }
                            }
                            Some(ClientEvent::Closed) | None => break 'outer,
                        }
                    }
                    _ = tokio::time::sleep_until(wait_until) => break,
                }
            }
            if tokio::time::Instant::now() >= reconnect_deadline {
                break 'outer;
            }

            // Attempt re-attach while remaining immediately responsive to local pane close,
            // typing/resizes, and the 60 s wall-clock reconnect budget.
            let attach_res = {
                let attach_fut = open_remote_attach(&hub, &host, &params, tracked_seq);
                tokio::pin!(attach_fut);
                loop {
                    tokio::select! {
                        res = &mut attach_fut => break Some(res),
                        ev = client_rx.recv() => {
                            match ev {
                                Some(ClientEvent::Input(bytes)) => {
                                    if bytes.contains(&0x03) {
                                        pending_input.clear();
                                    }
                                    buffer_input(&mut pending_input, &bytes);
                                }
                                Some(ClientEvent::Resize(bytes)) => {
                                    if ResizePayload::decode(&bytes).is_ok() {
                                        latest_resize = Some(bytes);
                                    }
                                }
                                Some(ClientEvent::Closed) | None => break None,
                            }
                        }
                        _ = tokio::time::sleep_until(reconnect_deadline) => break None,
                    }
                }
            };
            let Some(attach_res) = attach_res else {
                break 'outer;
            };

            match attach_res {
                Ok((mut new_remote, new_gen, new_ack, ft, payload)) => {
                    // Replay coalesced latest resize & buffered keystrokes before clearing.
                    if let Some(ref resize_bytes) = latest_resize
                        && write_data_frame_async(&mut new_remote, FRAME_RESIZE, resize_bytes)
                            .await
                            .is_err()
                    {
                        hub.mark_transport_broken(
                            &host,
                            new_gen,
                            "remote resize replay failed during splice",
                        )
                        .await;
                        continue;
                    }
                    if !pending_input.is_empty() {
                        match write_data_frame_async(&mut new_remote, FRAME_INPUT, &pending_input)
                            .await
                        {
                            Ok(()) => pending_input.clear(),
                            Err(_) => {
                                // Keep `pending_input` intact, evict the broken transport, and retry.
                                hub.mark_transport_broken(
                                    &host,
                                    new_gen,
                                    "remote input replay failed during splice",
                                )
                                .await;
                                continue;
                            }
                        }
                    }

                    tracked_seq = Some(new_ack.snapshot_seq);

                    // When reconnect fell back to a full/viewport snapshot (not a
                    // gapless delta), emit RIS + CSI 3 J before the snapshot so the
                    // client terminal clears stale screen state instead of overlaying
                    // the snapshot on top of old cells.
                    if !new_ack.delta_resumed
                        && write_data_frame_async(
                            &mut local_writer,
                            FRAME_PTY_OUTPUT,
                            crate::pty::VT_RESYNC_RESET_PREFIX,
                        )
                        .await
                        .is_err()
                    {
                        break 'outer;
                    }

                    // Forward the resync snapshot or delta to the local client.
                    if write_adapted_frame(&mut local_writer, ft, &payload, client_accepts_zstd)
                        .await
                        .is_err()
                    {
                        break 'outer;
                    }

                    if client_accepts_link_status {
                        let (kind, rtt) = hub.host_transport_snapshot(&host).await;
                        let status = LinkStatusPayload {
                            state: "connected".to_owned(),
                            host: Some(host.clone()),
                            transport: Some(transport_str(kind).to_owned()),
                            rtt_ms: rtt,
                            attempt,
                            message: Some(if new_ack.delta_resumed {
                                "gapless delta resumed".to_owned()
                            } else {
                                "snapshot resynced".to_owned()
                            }),
                        };
                        if let Ok(json) = serde_json::to_vec(&status) {
                            let _ =
                                write_data_frame_async(&mut local_writer, FRAME_LINK_STATUS, &json)
                                    .await;
                        }
                    }

                    remote_stream = new_remote;
                    stream_gen = new_gen;
                    break;
                }
                Err(rpc_err) if rpc_err.code == ErrorCode::NotFound => {
                    // Block actually exited / was closed on remote -> cleanly end stream.
                    break 'outer;
                }
                Err(_) => {
                    // Transient transport failure; keep splicing until deadline.
                    if tokio::time::Instant::now() >= reconnect_deadline {
                        break 'outer;
                    }
                }
            }
        }
    }

    Ok(())
}

/// Runs a single bidirectional splice session between `local_stream` and `remote_stream`
/// without reconnect orchestration. Exposed for cancel-safety chaos testing.
pub async fn splice_bidirectional_once<L, R>(
    local_stream: L,
    remote_stream: R,
    client_accepts_zstd: bool,
) -> io::Result<()>
where
    L: AsyncRead + AsyncWrite + Unpin + Send + 'static,
    R: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    let (local_reader, mut local_writer) = tokio::io::split(local_stream);
    let (client_tx, mut client_rx) = mpsc::channel::<ClientEvent>(64);
    let _local_read_guard = spawn_local_reader(local_reader, client_tx);
    let mut tracked_seq = None;
    let mut pending_input = Vec::new();
    let mut latest_resize = None;
    let _ = pump_remote_stream(
        &mut local_writer,
        &mut client_rx,
        remote_stream,
        client_accepts_zstd,
        &mut tracked_seq,
        &mut pending_input,
        &mut latest_resize,
    )
    .await;
    Ok(())
}

fn spawn_local_reader<R>(mut local_reader: R, client_tx: mpsc::Sender<ClientEvent>) -> AbortOnDrop
where
    R: AsyncRead + Unpin + Send + 'static,
{
    AbortOnDrop(tokio::spawn(async move {
        let mut buf = Vec::with_capacity(4096);
        loop {
            match read_data_frame_async(&mut local_reader, &mut buf).await {
                Ok(Some(FRAME_INPUT)) => {
                    let payload = std::mem::take(&mut buf);
                    if client_tx.send(ClientEvent::Input(payload)).await.is_err() {
                        break;
                    }
                }
                Ok(Some(FRAME_RESIZE)) => {
                    let payload = std::mem::take(&mut buf);
                    if client_tx.send(ClientEvent::Resize(payload)).await.is_err() {
                        break;
                    }
                }
                Ok(Some(_)) => {}
                Ok(None) | Err(_) => {
                    let _ = client_tx.send(ClientEvent::Closed).await;
                    break;
                }
            }
        }
    }))
}

async fn pump_remote_stream<W, R>(
    local_writer: &mut W,
    client_rx: &mut mpsc::Receiver<ClientEvent>,
    remote_stream: R,
    client_accepts_zstd: bool,
    tracked_seq: &mut Option<u64>,
    pending_input: &mut Vec<u8>,
    latest_resize: &mut Option<Vec<u8>>,
) -> bool
where
    W: AsyncWrite + Unpin,
    R: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    let (mut remote_reader, mut remote_writer) = tokio::io::split(remote_stream);
    let (remote_tx, mut remote_rx) = mpsc::channel::<(u8, Vec<u8>)>(64);
    let _remote_read_guard = AbortOnDrop(tokio::spawn(async move {
        let mut buf = Vec::with_capacity(16 * 1024);
        loop {
            match read_data_frame_async(&mut remote_reader, &mut buf).await {
                Ok(Some(ft)) => {
                    let payload = std::mem::take(&mut buf);
                    if remote_tx.send((ft, payload)).await.is_err() {
                        break;
                    }
                }
                Ok(None) | Err(_) => break,
            }
        }
    }));

    loop {
        tokio::select! {
            ev = client_rx.recv() => {
                match ev {
                    Some(ClientEvent::Input(bytes)) => {
                        if write_data_frame_async(&mut remote_writer, FRAME_INPUT, &bytes).await.is_err() {
                            buffer_input(pending_input, &bytes);
                            return true;
                        }
                    }
                    Some(ClientEvent::Resize(bytes)) => {
                        *latest_resize = Some(bytes.clone());
                        if write_data_frame_async(&mut remote_writer, FRAME_RESIZE, &bytes).await.is_err() {
                            return true;
                        }
                    }
                    Some(ClientEvent::Closed) | None => return false,
                }
            }
            rf = remote_rx.recv() => {
                match rf {
                    Some((ft, payload)) => {
                        // Remote WAN streams use pacing/batching (multiple PTY seqs per frame)
                        // and snapshot/viewport resyncs without per-frame wire seqs; once any
                        // output/resync frame arrives, clear `tracked_seq` so reconnects request
                        // a clean snapshot instead of duplicating already-rendered PTY bytes.
                        if matches!(
                            ft,
                            FRAME_PTY_OUTPUT
                                | FRAME_PTY_OUTPUT_ZSTD
                                | FRAME_VT_SNAPSHOT
                                | FRAME_VT_SNAPSHOT_ZSTD
                                | FRAME_VT_VIEWPORT_ZSTD
                        ) {
                            *tracked_seq = None;
                        }
                        if write_adapted_frame(
                            local_writer,
                            ft,
                            &payload,
                            client_accepts_zstd,
                        ).await.is_err() {
                            return false;
                        }
                    }
                    None => return true,
                }
            }
        }
    }
}

fn buffer_input(pending: &mut Vec<u8>, bytes: &[u8]) {
    if pending.len() + bytes.len() <= INPUT_BUFFER_MAX_BYTES {
        pending.extend_from_slice(bytes);
    } else if bytes.len() <= INPUT_BUFFER_MAX_BYTES {
        let drop_n = (pending.len() + bytes.len()) - INPUT_BUFFER_MAX_BYTES;
        pending.drain(..drop_n);
        pending.extend_from_slice(bytes);
    }
}

fn transport_str(kind: HostTransportKind) -> &'static str {
    match kind {
        HostTransportKind::Quic => "quic",
        HostTransportKind::SshMux => "ssh_mux",
        HostTransportKind::None => "none",
        HostTransportKind::Unknown => "unknown",
    }
}

const ATTACH_HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(10);

async fn open_remote_attach(
    hub: &Arc<RemoteHub>,
    host: &str,
    params: &DataAttachParams,
    last_seq: Option<u64>,
) -> Result<
    (
        super::transport::BoxedStream,
        u64,
        DataAttachResult,
        u8,
        Vec<u8>,
    ),
    RpcError,
> {
    let (mut remote_stream, stream_gen) = hub.open_host_stream(host).await?;
    let remote_req = Request {
        id: 1,
        method: "data.attach".to_owned(),
        params: serde_json::to_value(DataAttachParams {
            block: params.block,
            last_seq,
            // Always use zstd + WAN pacing on the hub<->remote wire!
            accept_zstd: true,
            remote_pacing: true,
            accept_link_status: false,
        })
        .map_err(|e| RpcError::new(ErrorCode::Internal, e.to_string()))?,
        token: None,
        host: None,
    };
    match tokio::time::timeout(
        ATTACH_HANDSHAKE_TIMEOUT,
        write_control_request(&mut remote_stream, &remote_req),
    )
    .await
    {
        Ok(Ok(())) => {}
        Ok(Err(e)) => {
            hub.mark_transport_broken(host, stream_gen, &e.to_string())
                .await;
            return Err(RpcError::new(
                ErrorCode::Internal,
                format!("remote attach write failed: {e}"),
            ));
        }
        Err(_) => {
            hub.mark_transport_broken(host, stream_gen, "remote attach write timed out")
                .await;
            return Err(RpcError::new(
                ErrorCode::Internal,
                "remote attach write timed out",
            ));
        }
    }

    let resp = match tokio::time::timeout(
        ATTACH_HANDSHAKE_TIMEOUT,
        read_control_response(&mut remote_stream),
    )
    .await
    {
        Ok(Ok(r)) => r,
        Ok(Err(e)) => {
            hub.mark_transport_broken(host, stream_gen, &e.to_string())
                .await;
            return Err(RpcError::new(
                ErrorCode::Internal,
                format!("remote attach read failed: {e}"),
            ));
        }
        Err(_) => {
            hub.mark_transport_broken(host, stream_gen, "remote attach read timed out")
                .await;
            return Err(RpcError::new(
                ErrorCode::Internal,
                "remote attach read timed out",
            ));
        }
    };
    if let Some(err) = resp.error {
        return Err(err);
    }
    let ack: DataAttachResult =
        serde_json::from_value(resp.result.unwrap_or_default()).map_err(|e| {
            RpcError::new(
                ErrorCode::Internal,
                format!("invalid remote attach ack: {e}"),
            )
        })?;

    let mut initial_payload = Vec::new();
    let initial_ft = match tokio::time::timeout(
        ATTACH_HANDSHAKE_TIMEOUT,
        read_data_frame_async(&mut remote_stream, &mut initial_payload),
    )
    .await
    {
        Ok(Ok(Some(ft))) => ft,
        Ok(Ok(None)) => {
            hub.mark_transport_broken(host, stream_gen, "remote EOF before initial snapshot")
                .await;
            return Err(RpcError::new(
                ErrorCode::Internal,
                "remote EOF before initial snapshot",
            ));
        }
        Ok(Err(e)) => {
            hub.mark_transport_broken(host, stream_gen, &e.to_string())
                .await;
            return Err(RpcError::new(
                ErrorCode::Internal,
                format!("remote snapshot read failed: {e}"),
            ));
        }
        Err(_) => {
            hub.mark_transport_broken(host, stream_gen, "remote snapshot read timed out")
                .await;
            return Err(RpcError::new(
                ErrorCode::Internal,
                "remote snapshot read timed out",
            ));
        }
    };

    Ok((remote_stream, stream_gen, ack, initial_ft, initial_payload))
}

async fn write_adapted_frame<W: AsyncWriteExt + Unpin>(
    writer: &mut W,
    frame_type: u8,
    payload: &[u8],
    client_accepts_zstd: bool,
) -> io::Result<()> {
    if client_accepts_zstd {
        return write_data_frame_async(writer, frame_type, payload).await;
    }
    match frame_type {
        FRAME_VT_SNAPSHOT_ZSTD | FRAME_VT_VIEWPORT_ZSTD => {
            let raw = decompress_frame_payload(payload, MAX_DATA_FRAME_BYTES)?;
            write_data_frame_async(writer, FRAME_VT_SNAPSHOT, &raw).await
        }
        FRAME_PTY_OUTPUT_ZSTD => {
            let raw = decompress_frame_payload(payload, MAX_DATA_FRAME_BYTES)?;
            write_data_frame_async(writer, FRAME_PTY_OUTPUT, &raw).await
        }
        other => write_data_frame_async(writer, other, payload).await,
    }
}

async fn write_control_request<W: AsyncWriteExt + Unpin>(
    writer: &mut W,
    req: &Request,
) -> io::Result<()> {
    let bytes = serde_json::to_vec(req).map_err(io::Error::other)?;
    let header = (bytes.len() as u32).to_be_bytes();
    writer.write_all(&header).await?;
    writer.write_all(&bytes).await?;
    writer.flush().await
}

async fn write_control_response<W: AsyncWriteExt + Unpin>(
    writer: &mut W,
    resp: &Response,
) -> io::Result<()> {
    let bytes = serde_json::to_vec(resp).map_err(io::Error::other)?;
    let header = (bytes.len() as u32).to_be_bytes();
    writer.write_all(&header).await?;
    writer.write_all(&bytes).await?;
    writer.flush().await
}

async fn read_control_response<R: AsyncReadExt + Unpin>(reader: &mut R) -> io::Result<Response> {
    let mut header = [0u8; 4];
    reader.read_exact(&mut header).await?;
    let len = u32::from_be_bytes(header) as usize;
    if len > nd7_proto::control::MAX_CONTROL_FRAME_BYTES {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "control frame too large",
        ));
    }
    let mut buf = Vec::with_capacity(len.min(MAX_FRAME_INITIAL_RESERVE));
    if len > 0 {
        reader.take(len as u64).read_to_end(&mut buf).await?;
        if buf.len() != len {
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "truncated control frame payload",
            ));
        }
    }
    serde_json::from_slice(&buf).map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))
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
    writer.flush().await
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
            "data frame exceeds max limit",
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
