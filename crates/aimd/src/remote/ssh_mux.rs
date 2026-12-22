//! Multiplexed SSH-stdio fallback transport (`yamux` over a single `ssh -T` pipe)
//! plus the server-side `aimd remote-stdio` bridge.
//!
//! Used automatically when:
//! - `ssh -G` reports `ProxyJump` / `ProxyCommand` (0 ms fast-path), or
//! - UDP QUIC is blocked by a firewall (Happy Eyeballs 300 ms fallback).

use std::{
    future::poll_fn,
    io,
    path::PathBuf,
    pin::Pin,
    process::Stdio,
    sync::{
        Arc,
        atomic::{AtomicBool, AtomicU32, Ordering},
    },
    task::{Context, Poll},
    time::{Duration, Instant},
};

use nd7_proto::{
    control::{Request, Response},
    methods::EmptyParams,
};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, ReadBuf},
    net::UnixStream,
    process::{Child, Command},
    sync::{mpsc, oneshot},
};
use tokio_util::compat::{FuturesAsyncReadCompatExt, TokioAsyncReadCompatExt};

use super::ssh_config::{
    build_remote_aimd_command, preferred_pq_ssh_kex_option, validate_ssh_target,
};

/// Magic framing preamble emitted by `aimd remote-stdio` before yamux bytes begin.
/// Allows the client to skip any stray shell profile/MOTD lines safely.
pub const AIMUX_PREAMBLE: &[u8] = b"AIMUX01\n";
const MAX_PREAMBLE_SKIP_BYTES: usize = 64 * 1024;
const MAX_STDERR_CAPTURE_BYTES: usize = 8 * 1024;
const STDERR_DRAIN_TIMEOUT: Duration = Duration::from_millis(250);
const MAX_MUX_STREAMS: usize = 128;
/// Extra yamux stream-table headroom so a permit release racing ahead of yamux's
/// async `on_drop_stream` poll can never trigger yamux's internal `TooManyStreams`
/// connection cleanup.
const YAMUX_STREAM_HEADROOM: usize = 16;
const MUX_PING_INTERVAL: Duration = Duration::from_secs(2);
const MUX_PING_TIMEOUT: Duration = Duration::from_secs(2);

/// Logical stream opened over [`SshMuxTransport`]. Releases its concurrency
/// permit on drop so hitting `MAX_MUX_STREAMS` rejects only the excess open
/// without triggering yamux's fatal internal `TooManyStreams` cleanup.
#[derive(Debug)]
pub struct SshMuxStream {
    inner: tokio_util::compat::Compat<yamux::Stream>,
    _permit: tokio::sync::OwnedSemaphorePermit,
}

impl AsyncRead for SshMuxStream {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_read(cx, buf)
    }
}

impl AsyncWrite for SshMuxStream {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        Pin::new(&mut self.inner).poll_write(cx, buf)
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.inner).poll_shutdown(cx)
    }
}

struct AbortOnDrop(Option<tokio::task::JoinHandle<()>>);

impl AbortOnDrop {
    fn new(handle: tokio::task::JoinHandle<()>) -> Self {
        Self(Some(handle))
    }

    fn take(&mut self) -> Option<tokio::task::JoinHandle<()>> {
        self.0.take()
    }
}

impl Drop for AbortOnDrop {
    fn drop(&mut self) {
        if let Some(h) = self.0.take() {
            h.abort();
        }
    }
}

/// Combines an independent `AsyncRead` and `AsyncWrite` (such as child `stdout` + `stdin`)
/// into one bidirectional `tokio::io::AsyncRead + AsyncWrite` stream.
pub struct DuplexIo<R, W> {
    reader: R,
    writer: W,
}

impl<R, W> DuplexIo<R, W> {
    pub fn new(reader: R, writer: W) -> Self {
        Self { reader, writer }
    }
}

impl<R: AsyncRead + Unpin, W: Unpin> AsyncRead for DuplexIo<R, W> {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        Pin::new(&mut self.reader).poll_read(cx, buf)
    }
}

impl<R: Unpin, W: AsyncWrite + Unpin> AsyncWrite for DuplexIo<R, W> {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        Pin::new(&mut self.writer).poll_write(cx, buf)
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.writer).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.writer).poll_shutdown(cx)
    }
}

/// Client-side multiplexed stream handle backed by a `yamux::Connection` over
/// `ssh -T ... 'sh -c "... exec aimd remote-stdio"'` (or an in-memory/test pipe).
pub struct SshMuxTransport {
    open_tx: mpsc::Sender<oneshot::Sender<io::Result<yamux::Stream>>>,
    stream_permits: Arc<tokio::sync::Semaphore>,
    closed: Arc<AtomicBool>,
    rtt_ms: Arc<AtomicU32>,
    driver_handle: tokio::sync::Mutex<Option<tokio::task::JoinHandle<()>>>,
    watchdog_handle: tokio::sync::Mutex<Option<tokio::task::JoinHandle<()>>>,
    stderr_handle: tokio::sync::Mutex<Option<tokio::task::JoinHandle<()>>>,
    child: tokio::sync::Mutex<Option<Child>>,
}

impl SshMuxTransport {
    /// Spawns hardened `ssh -T` to `ssh_target`, verifies the `AIMUX01\n` preamble,
    /// and starts the `yamux` client driver + 2 s heartbeat watchdog.
    pub async fn connect_ssh(ssh_target: &str) -> Result<Arc<Self>, String> {
        let target = validate_ssh_target(ssh_target)?;
        let remote_cmd = build_remote_aimd_command("remote-stdio");

        let mut cmd = Command::new("ssh");
        cmd.args([
            "-T",
            "-e",
            "none",
            "-o",
            "BatchMode=yes",
            "-o",
            "ConnectTimeout=8",
            "-o",
            "ServerAliveInterval=5",
            "-o",
            "ServerAliveCountMax=2",
        ]);
        if let Some(kex_opt) = preferred_pq_ssh_kex_option() {
            cmd.args(["-o", kex_opt]);
        }
        cmd.args(["--", &target, &remote_cmd])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true);

        let mut child = cmd
            .spawn()
            .map_err(|e| format!("failed to spawn ssh for {target}: {e}"))?;

        let stdin = child
            .stdin
            .take()
            .ok_or_else(|| "missing ssh stdin".to_owned())?;
        let mut stdout = child
            .stdout
            .take()
            .ok_or_else(|| "missing ssh stdout".to_owned())?;
        let stderr = child.stderr.take();
        let stderr_capture = Arc::new(std::sync::Mutex::new(Vec::<u8>::new()));
        let stderr_capture_bg = Arc::clone(&stderr_capture);
        let mut stderr_guard = AbortOnDrop::new(tokio::spawn(async move {
            if let Some(mut err_r) = stderr {
                let mut chunk = [0u8; 4096];
                loop {
                    match err_r.read(&mut chunk).await {
                        Ok(0) | Err(_) => break,
                        Ok(n) => {
                            let mut cap = stderr_capture_bg
                                .lock()
                                .expect("stderr capture lock poisoned");
                            if cap.len() < MAX_STDERR_CAPTURE_BYTES {
                                let remaining = MAX_STDERR_CAPTURE_BYTES - cap.len();
                                cap.extend_from_slice(&chunk[..n.min(remaining)]);
                            }
                        }
                    }
                }
            }
        }));

        let collect_stderr =
            |stderr_guard: &mut AbortOnDrop, stderr_capture: &Arc<std::sync::Mutex<Vec<u8>>>| {
                let handle = stderr_guard.take();
                let capture = Arc::clone(stderr_capture);
                async move {
                    if let Some(mut h) = handle
                        && tokio::time::timeout(STDERR_DRAIN_TIMEOUT, &mut h)
                            .await
                            .is_err()
                    {
                        h.abort();
                    }
                    let bytes = capture
                        .lock()
                        .expect("stderr capture lock poisoned")
                        .clone();
                    String::from_utf8_lossy(&bytes).trim().to_owned()
                }
            };

        let preamble_res =
            tokio::time::timeout(Duration::from_secs(10), read_until_preamble(&mut stdout)).await;
        match preamble_res {
            Ok(Ok(())) => {}
            Ok(Err(e)) => {
                let _ = child.kill().await;
                let _ = child.wait().await;
                let stderr_msg = collect_stderr(&mut stderr_guard, &stderr_capture).await;
                let detail = if stderr_msg.is_empty() {
                    e.to_string()
                } else {
                    format!("{e} (ssh stderr: {stderr_msg})")
                };
                return Err(format!("SSH mux handshake failed for {target}: {detail}"));
            }
            Err(_) => {
                let _ = child.kill().await;
                let _ = child.wait().await;
                let stderr_msg = collect_stderr(&mut stderr_guard, &stderr_capture).await;
                let detail = if stderr_msg.is_empty() {
                    "timed out waiting for aimd remote-stdio preamble".to_owned()
                } else {
                    format!("timed out (ssh stderr: {stderr_msg})")
                };
                return Err(format!("SSH mux handshake failed for {target}: {detail}"));
            }
        }

        let io = DuplexIo::new(stdout, stdin);
        let transport = Self::from_io_inner(io, Some(child), stderr_guard.take(), true);
        Ok(transport)
    }

    /// Wraps any bidirectional `AsyncRead + AsyncWrite` in a `yamux` client transport.
    /// Used both by [`Self::connect_ssh`] and by local chaos/unit tests.
    pub fn from_io<S>(io: S, child: Option<Child>, enable_watchdog: bool) -> Arc<Self>
    where
        S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
    {
        Self::from_io_inner(io, child, None, enable_watchdog)
    }

    fn from_io_inner<S>(
        io: S,
        child: Option<Child>,
        stderr_handle: Option<tokio::task::JoinHandle<()>>,
        enable_watchdog: bool,
    ) -> Arc<Self>
    where
        S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
    {
        let mut cfg = yamux::Config::default();
        cfg.set_max_num_streams(MAX_MUX_STREAMS + YAMUX_STREAM_HEADROOM);
        cfg.set_max_connection_receive_window(Some(
            (MAX_MUX_STREAMS + YAMUX_STREAM_HEADROOM) * 256 * 1024,
        ));
        let mut conn = yamux::Connection::new(io.compat(), cfg, yamux::Mode::Client);

        let (open_tx, mut open_rx) =
            mpsc::channel::<oneshot::Sender<io::Result<yamux::Stream>>>(64);
        let closed = Arc::new(AtomicBool::new(false));
        let closed_driver = Arc::clone(&closed);

        let driver_handle = tokio::spawn(async move {
            let mut pending_reply: Option<oneshot::Sender<io::Result<yamux::Stream>>> = None;

            let _ = poll_fn(|cx| {
                loop {
                    let mut made_progress = false;

                    // 1. Always pump incoming frames & flush pending outbound frames/wakers.
                    loop {
                        match conn.poll_next_inbound(cx) {
                            Poll::Ready(Some(Ok(_unexpected_inbound))) => {
                                made_progress = true;
                            }
                            Poll::Ready(Some(Err(_))) | Poll::Ready(None) => {
                                return Poll::Ready(());
                            }
                            Poll::Pending => break,
                        }
                    }

                    // 2. Satisfy outbound stream open requests, then loop back to step 1
                    //    so yamux immediately flushes the newly created stream's frames.
                    if pending_reply.is_none() {
                        match open_rx.poll_recv(cx) {
                            Poll::Ready(Some(tx)) => {
                                pending_reply = Some(tx);
                                made_progress = true;
                            }
                            Poll::Ready(None) => return Poll::Ready(()),
                            Poll::Pending => {}
                        }
                    }
                    if let Some(reply_tx) = pending_reply.take() {
                        match conn.poll_new_outbound(cx) {
                            Poll::Ready(Ok(stream)) => {
                                let _ = reply_tx.send(Ok(stream));
                                made_progress = true;
                            }
                            Poll::Ready(Err(yamux::ConnectionError::TooManyStreams)) => {
                                let _ = reply_tx.send(Err(io::Error::new(
                                    io::ErrorKind::WouldBlock,
                                    "SSH mux stream limit reached (TooManyStreams)",
                                )));
                                made_progress = true;
                            }
                            Poll::Ready(Err(e)) => {
                                let _ = reply_tx.send(Err(io::Error::other(e.to_string())));
                                return Poll::Ready(());
                            }
                            Poll::Pending => {
                                pending_reply = Some(reply_tx);
                            }
                        }
                    }

                    if !made_progress {
                        return Poll::Pending;
                    }
                }
            })
            .await;

            closed_driver.store(true, Ordering::Release);
            if let Some(tx) = pending_reply {
                let _ = tx.send(Err(io::Error::new(
                    io::ErrorKind::BrokenPipe,
                    "SSH mux connection closed",
                )));
            }
        });

        let rtt_ms = Arc::new(AtomicU32::new(u32::MAX));
        let transport = Arc::new(Self {
            open_tx,
            stream_permits: Arc::new(tokio::sync::Semaphore::new(MAX_MUX_STREAMS)),
            closed,
            rtt_ms,
            driver_handle: tokio::sync::Mutex::new(Some(driver_handle)),
            watchdog_handle: tokio::sync::Mutex::new(None),
            stderr_handle: tokio::sync::Mutex::new(stderr_handle),
            child: tokio::sync::Mutex::new(child),
        });

        if enable_watchdog {
            let weak = Arc::downgrade(&transport);
            let wd = tokio::spawn(async move {
                let mut consecutive_misses = 0u8;
                loop {
                    tokio::time::sleep(MUX_PING_INTERVAL).await;
                    let Some(t) = weak.upgrade() else {
                        break;
                    };
                    if t.is_closed() {
                        break;
                    }
                    match tokio::time::timeout(MUX_PING_TIMEOUT, t.ping_once()).await {
                        Ok(Ok(ms)) => {
                            consecutive_misses = 0;
                            t.rtt_ms.store(ms, Ordering::Relaxed);
                        }
                        _ => {
                            consecutive_misses = consecutive_misses.saturating_add(1);
                            if consecutive_misses >= 2 {
                                t.close().await;
                                break;
                            }
                        }
                    }
                }
            });
            if let Ok(mut guard) = transport.watchdog_handle.try_lock() {
                *guard = Some(wd);
            }
        }

        transport
    }

    /// Opens a fresh independent `yamux` stream over the single SSH pipe.
    pub async fn open_stream(&self) -> io::Result<SshMuxStream> {
        if self.is_closed() {
            return Err(io::Error::new(
                io::ErrorKind::BrokenPipe,
                "SSH mux transport is closed",
            ));
        }
        let permit = Arc::clone(&self.stream_permits)
            .try_acquire_owned()
            .map_err(|_| {
                io::Error::new(
                    io::ErrorKind::WouldBlock,
                    "SSH mux stream limit reached (TooManyStreams)",
                )
            })?;
        let (tx, rx) = oneshot::channel();
        self.open_tx
            .send(tx)
            .await
            .map_err(|_| io::Error::new(io::ErrorKind::BrokenPipe, "SSH mux driver stopped"))?;
        let stream = rx
            .await
            .map_err(|_| io::Error::new(io::ErrorKind::BrokenPipe, "SSH mux driver dropped"))??;
        Ok(SshMuxStream {
            inner: stream.compat(),
            _permit: permit,
        })
    }

    /// Sends a lightweight `server.version` RPC over a fresh yamux stream to
    /// measure real end-to-end RTT and verify liveness.
    pub async fn ping_once(&self) -> io::Result<u32> {
        let start = Instant::now();
        let mut stream = self.open_stream().await?;
        let req = Request {
            id: 1,
            method: "server.version".to_owned(),
            params: serde_json::to_value(EmptyParams {}).unwrap_or_default(),
            token: None,
            host: None,
        };
        let bytes = serde_json::to_vec(&req).map_err(io::Error::other)?;
        let header = (bytes.len() as u32).to_be_bytes();
        stream.write_all(&header).await?;
        stream.write_all(&bytes).await?;
        stream.flush().await?;

        let mut resp_len = [0u8; 4];
        stream.read_exact(&mut resp_len).await?;
        let len = u32::from_be_bytes(resp_len) as usize;
        if len > nd7_proto::control::MAX_CONTROL_FRAME_BYTES {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "oversized ping response",
            ));
        }
        let mut resp_buf = Vec::with_capacity(len.min(64 * 1024));
        if len > 0 {
            stream.take(len as u64).read_to_end(&mut resp_buf).await?;
            if resp_buf.len() != len {
                return Err(io::Error::new(
                    io::ErrorKind::UnexpectedEof,
                    "truncated ping response",
                ));
            }
        }
        let _resp: Response = serde_json::from_slice(&resp_buf)
            .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))?;
        Ok(start.elapsed().as_millis().min(u128::from(u32::MAX)) as u32)
    }

    pub fn rtt_ms(&self) -> Option<u32> {
        let v = self.rtt_ms.load(Ordering::Relaxed);
        (v != u32::MAX).then_some(v)
    }

    pub fn is_closed(&self) -> bool {
        self.closed.load(Ordering::Acquire)
    }

    pub async fn close(&self) {
        self.closed.store(true, Ordering::Release);
        let cur_task = tokio::task::try_id();
        if let Some(wd) = self.watchdog_handle.lock().await.take()
            && cur_task != Some(wd.id())
        {
            wd.abort();
        }
        if let Some(driver) = self.driver_handle.lock().await.take()
            && cur_task != Some(driver.id())
        {
            driver.abort();
        }
        if let Some(stderr_h) = self.stderr_handle.lock().await.take()
            && cur_task != Some(stderr_h.id())
        {
            stderr_h.abort();
        }
        if let Some(mut child) = self.child.lock().await.take() {
            let _ = child.kill().await;
            let _ = child.wait().await;
        }
    }
}

/// Reads bytes from `reader` until the exact `AIMUX01\n` preamble line is seen,
/// skipping stray shell profile / MOTD lines up to `MAX_PREAMBLE_SKIP_BYTES`.
pub async fn read_until_preamble<R: AsyncRead + Unpin>(reader: &mut R) -> io::Result<()> {
    let mut ring = Vec::with_capacity(AIMUX_PREAMBLE.len() * 2);
    let mut total_read = 0usize;
    let mut byte = [0u8; 1];
    while total_read < MAX_PREAMBLE_SKIP_BYTES {
        let n = reader.read(&mut byte).await?;
        if n == 0 {
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "EOF before AIMUX01 preamble (is `aimd` installed on the remote host?)",
            ));
        }
        total_read += 1;
        ring.push(byte[0]);
        if ring.ends_with(AIMUX_PREAMBLE) {
            return Ok(());
        }
        if ring.len() > AIMUX_PREAMBLE.len() * 2 {
            let drain = ring.len() - AIMUX_PREAMBLE.len();
            ring.drain(..drain);
        }
    }
    Err(io::Error::new(
        io::ErrorKind::InvalidData,
        "exceeded 64 KiB scanning for AIMUX01 preamble (noisy remote shell stdout?)",
    ))
}

/// Server-side `aimd remote-stdio` loop: writes `AIMUX01\n` to stdout, then runs a
/// `yamux` server bridging every incoming stream directly to remote `owner.sock`.
pub async fn run_remote_stdio_bridge(owner_sock: PathBuf) -> io::Result<()> {
    let mut stdout = tokio::io::stdout();
    stdout.write_all(AIMUX_PREAMBLE).await?;
    stdout.flush().await?;
    let stdin = tokio::io::stdin();
    let io = DuplexIo::new(stdin, stdout);
    run_mux_server_to_unix_socket(io, owner_sock).await
}

/// Generic `yamux` server bridging incoming logical streams to `owner_sock`.
/// Exposed for integration/chaos tests over in-memory duplex pipes.
pub async fn run_mux_server_to_unix_socket<S>(io: S, owner_sock: PathBuf) -> io::Result<()>
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    let mut cfg = yamux::Config::default();
    cfg.set_max_num_streams(MAX_MUX_STREAMS + YAMUX_STREAM_HEADROOM);
    cfg.set_max_connection_receive_window(Some(
        (MAX_MUX_STREAMS + YAMUX_STREAM_HEADROOM) * 256 * 1024,
    ));
    let mut conn = yamux::Connection::new(io.compat(), cfg, yamux::Mode::Server);

    loop {
        let next = poll_fn(|cx| conn.poll_next_inbound(cx)).await;
        match next {
            Some(Ok(stream)) => {
                let sock_path = owner_sock.clone();
                tokio::spawn(async move {
                    let mut mux_stream = stream.compat();
                    if let Ok(mut unix_stream) = UnixStream::connect(&sock_path).await {
                        let _ =
                            tokio::io::copy_bidirectional(&mut mux_stream, &mut unix_stream).await;
                    }
                });
            }
            Some(Err(_)) | None => break,
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn preamble_scanner_skips_motd_noise() {
        let mut noisy = Vec::new();
        noisy.extend_from_slice(b"Welcome to Ubuntu 24.04 LTS\nLast login: Mon\n");
        noisy.extend_from_slice(AIMUX_PREAMBLE);
        noisy.extend_from_slice(b"PAYLOAD");

        let mut cursor = std::io::Cursor::new(noisy);
        read_until_preamble(&mut cursor).await.unwrap();
        let mut rest = Vec::new();
        cursor.read_to_end(&mut rest).await.unwrap();
        assert_eq!(rest, b"PAYLOAD");
    }

    #[tokio::test]
    async fn ping_once_rejects_truncated_large_response_without_upfront_alloc() {
        let (client_io, server_io) = tokio::io::duplex(64 * 1024);
        let transport = SshMuxTransport::from_io(client_io, None, false);

        // Mock yamux server that reads the ping request and replies with a 16 MiB
        // claimed length prefix followed by 5 bytes + EOF.
        let server_task = tokio::spawn(async move {
            let mut conn = yamux::Connection::new(
                server_io.compat(),
                yamux::Config::default(),
                yamux::Mode::Server,
            );
            while let Some(Ok(stream)) = poll_fn(|cx| conn.poll_next_inbound(cx)).await {
                tokio::spawn(async move {
                    let mut s = stream.compat();
                    let mut len_buf = [0u8; 4];
                    if s.read_exact(&mut len_buf).await.is_ok() {
                        let req_len = u32::from_be_bytes(len_buf) as usize;
                        let mut req_body = vec![0u8; req_len];
                        let _ = s.read_exact(&mut req_body).await;
                        let claimed =
                            (nd7_proto::control::MAX_CONTROL_FRAME_BYTES as u32).to_be_bytes();
                        let _ = s.write_all(&claimed).await;
                        let _ = s.write_all(b"short").await;
                        let _ = s.shutdown().await;
                    }
                });
            }
        });

        let err = transport
            .ping_once()
            .await
            .expect_err("truncated ping response must fail");
        assert_eq!(err.kind(), io::ErrorKind::UnexpectedEof);
        transport.close().await;
        let _ = server_task.await;
    }
}
