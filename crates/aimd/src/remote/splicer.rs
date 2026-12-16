//! Transparent Local-Hub Stream Splicer for remote `data.attach`.
//!
//! Keeps the local client's `owner.sock` binary data stream open across
//! transient remote network drops:
//! - Buffers up to 4 KiB of outbound `0x02` keystrokes while `Reconnecting`
//! - Coalesces `0x03` resize frames (replaying only the latest size on reconnect)
//! - Tracks `last_seq` so reconnects use the remote's 64 KiB gapless delta ring
//!   before falling back to a zstd `0x05` VT snapshot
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

enum ClientEvent {
    Input(Vec<u8>),
    Resize(Vec<u8>),
    Closed,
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
    let (mut remote_stream, initial_ack, initial_ft, initial_payload) =
        match open_remote_attach(&hub, &host, &params, params.last_seq).await {
            Ok(ok) => ok,
            Err(err) => {
                let _ =
                    write_control_response(&mut local_stream, &Response::err(req.id, err)).await;
                return Ok(());
            }
        };

    let mut tracked_seq = initial_ack.snapshot_seq;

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

    let (mut local_reader, mut local_writer) = tokio::io::split(local_stream);
    let (client_tx, mut client_rx) = mpsc::channel::<ClientEvent>(64);

    // Reader task for local client -> hub (`0x02` input / `0x03` resize).
    let local_read_task = tokio::spawn(async move {
        let mut buf = Vec::with_capacity(4096);
        loop {
            match read_data_frame_async(&mut local_reader, &mut buf).await {
                Ok(Some(FRAME_INPUT)) => {
                    if client_tx
                        .send(ClientEvent::Input(buf.clone()))
                        .await
                        .is_err()
                    {
                        break;
                    }
                }
                Ok(Some(FRAME_RESIZE)) => {
                    if client_tx
                        .send(ClientEvent::Resize(buf.clone()))
                        .await
                        .is_err()
                    {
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
    });

    let mut pending_input: Vec<u8> = Vec::new();
    let mut latest_resize: Option<Vec<u8>> = None;

    'outer: loop {
        // Pump bidirectional frames while this remote stream is healthy.
        let mut remote_buf = Vec::with_capacity(16 * 1024);
        let stream_broken = loop {
            tokio::select! {
                ev = client_rx.recv() => {
                    match ev {
                        Some(ClientEvent::Input(bytes)) => {
                            if write_data_frame_async(&mut remote_stream, FRAME_INPUT, &bytes).await.is_err() {
                                buffer_input(&mut pending_input, &bytes);
                                break true;
                            }
                        }
                        Some(ClientEvent::Resize(bytes)) => {
                            latest_resize = Some(bytes.clone());
                            if write_data_frame_async(&mut remote_stream, FRAME_RESIZE, &bytes).await.is_err() {
                                break true;
                            }
                        }
                        Some(ClientEvent::Closed) | None => break false,
                    }
                }
                rf = read_data_frame_async(&mut remote_stream, &mut remote_buf) => {
                    match rf {
                        Ok(Some(ft)) => {
                            // Advance local seq estimate when output arrives; on reconnect
                            // remote either serves delta or falls back cleanly to snapshot.
                            if matches!(ft, FRAME_PTY_OUTPUT | FRAME_PTY_OUTPUT_ZSTD) {
                                tracked_seq = tracked_seq.saturating_add(1);
                            }
                            if write_adapted_frame(
                                &mut local_writer,
                                ft,
                                &remote_buf,
                                client_accepts_zstd,
                            ).await.is_err() {
                                break false;
                            }
                        }
                        Ok(None) | Err(_) => break true,
                    }
                }
            }
        };

        if !stream_broken {
            break 'outer;
        }

        // Remote stream dropped: keep local client open, buffer typing, and splice on recovery!
        let mut attempt = 0u32;
        hub.trigger_reconnect(&host).await;

        loop {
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

            // On attempt #1 try immediate Tier-2 Zero-SSH resume (0 ms delay);
            // on subsequent attempts drain client typing/resizes during the backoff window.
            let wait_ms = if attempt == 1 {
                5
            } else {
                RECONNECT_POLL_INTERVAL.as_millis() as u64
            };
            let wait_until = tokio::time::Instant::now() + Duration::from_millis(wait_ms);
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

            // Attempt re-attach using `tracked_seq` for gapless delta or zstd resync.
            match open_remote_attach(&hub, &host, &params, Some(tracked_seq)).await {
                Ok((mut new_remote, new_ack, ft, payload)) => {
                    tracked_seq = new_ack.snapshot_seq;

                    // Replay coalesced latest resize & buffered keystrokes first.
                    if let Some(ref resize_bytes) = latest_resize {
                        let _ = write_data_frame_async(&mut new_remote, FRAME_RESIZE, resize_bytes)
                            .await;
                    }
                    if !pending_input.is_empty() {
                        let _ =
                            write_data_frame_async(&mut new_remote, FRAME_INPUT, &pending_input)
                                .await;
                        pending_input.clear();
                    }

                    // If server sent a full snapshot (delta overflowed), prefix reset if needed.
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
                    break;
                }
                Err(rpc_err) if rpc_err.code == ErrorCode::NotFound => {
                    // Block actually exited / was closed on remote -> cleanly end stream.
                    break 'outer;
                }
                Err(_) => {
                    // Transient transport failure; keep splicing.
                    if attempt >= 400 {
                        // ~60s unreachable: notify disconnected and exit cleanly.
                        break 'outer;
                    }
                }
            }
        }
    }

    local_read_task.abort();
    Ok(())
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

async fn open_remote_attach(
    hub: &Arc<RemoteHub>,
    host: &str,
    params: &DataAttachParams,
    last_seq: Option<u64>,
) -> Result<(super::transport::BoxedStream, DataAttachResult, u8, Vec<u8>), RpcError> {
    let mut remote_stream = hub.open_host_stream(host).await?;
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
    write_control_request(&mut remote_stream, &remote_req)
        .await
        .map_err(|e| {
            RpcError::new(
                ErrorCode::Internal,
                format!("remote attach write failed: {e}"),
            )
        })?;

    let resp = read_control_response(&mut remote_stream)
        .await
        .map_err(|e| {
            RpcError::new(
                ErrorCode::Internal,
                format!("remote attach read failed: {e}"),
            )
        })?;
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
    let initial_ft = read_data_frame_async(&mut remote_stream, &mut initial_payload)
        .await
        .map_err(|e| {
            RpcError::new(
                ErrorCode::Internal,
                format!("remote snapshot read failed: {e}"),
            )
        })?
        .ok_or_else(|| RpcError::new(ErrorCode::Internal, "remote EOF before initial snapshot"))?;

    Ok((remote_stream, ack, initial_ft, initial_payload))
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
    let mut buf = vec![0u8; len];
    reader.read_exact(&mut buf).await?;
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
    buf.resize(payload_len, 0);
    if payload_len > 0 {
        reader.read_exact(buf).await?;
    }
    Ok(Some(header[4]))
}
