//! Aim Roam QUIC transport (`quinn` + `rustls` ring + `rcgen` Ed25519):
//!
//! - **Zero PKI:** ephemeral in-memory Ed25519 cert pinned by SHA-256 fingerprint
//!   delivered inside the authenticated SSH bootstrap response.
//! - **Tier-1 Roaming (0–90 s switches):** RFC 9000 connection migration via
//!   `endpoint.rebind()` on IP/network change or lid wake — zero dropped panes.
//! - **Tier-2 Zero-SSH Resume (up to 24 h sleep):** rotating in-memory
//!   `ResumeCredential` bound to an ephemeral client Ed25519 keypair reconnects
//!   directly over QUIC in <100 ms with zero SSH and zero YubiKey touch.
//! - **Hardened server:** 2 s auth timeout, per-IP failed-auth rate limit,
//!   `max_concurrent_bidi_streams = 128`, `uni = 0`, in-memory-only credentials.

use std::{
    collections::{HashMap, VecDeque},
    io,
    net::{IpAddr, Ipv4Addr, SocketAddr, UdpSocket},
    pin::Pin,
    sync::{Arc, Mutex},
    task::{Context, Poll},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use ed25519_dalek::{Signature, Signer, SigningKey, Verifier, VerifyingKey};
use nd7_proto::{
    PROTOCOL_VERSION,
    methods::{RemoteIssueTicketResult, RemoteRevokeAllResult},
};
use quinn::{
    ClientConfig, Connection, Endpoint, RecvStream, SendStream, ServerConfig, TransportConfig,
};
use rand_core::{OsRng, RngCore};
use rustls::{
    DigitallySignedStruct, SignatureScheme,
    client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier},
    pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer, ServerName, UnixTime},
};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, ReadBuf};

use crate::{
    peer::current_uid,
    server::{detect_linux_linger, handle_owner_stream},
    state::ServerState,
};

const ALPN_AIM_ROAM: &[u8] = b"aim-roam/1";
const SERVER_IDLE_TIMEOUT: Duration = Duration::from_secs(90);
const CLIENT_KEEPALIVE: Duration = Duration::from_secs(2);
const CLIENT_IDLE_TIMEOUT: Duration = Duration::from_secs(15);
const AUTH_TIMEOUT: Duration = Duration::from_secs(2);
const DEFAULT_BOOTSTRAP_TTL_SECS: u64 = 300;
const RESUME_CREDENTIAL_TTL_SECS: u64 = 24 * 60 * 60;
const RESUME_CLOCK_SKEW_MS: u64 = 60_000;
const AUTH_RATE_LIMIT_WINDOW: Duration = Duration::from_secs(60);
const AUTH_RATE_LIMIT_MAX_FAILURES: usize = 10;
const MAX_AUTH_FRAME_BYTES: usize = 4096;

/// Combines a QUIC `(RecvStream, SendStream)` pair into one bidirectional
/// `tokio::io::AsyncRead + AsyncWrite` stream.
pub struct QuicBiStream {
    recv: RecvStream,
    send: SendStream,
}

impl QuicBiStream {
    pub fn new(recv: RecvStream, send: SendStream) -> Self {
        Self { recv, send }
    }
}

impl AsyncRead for QuicBiStream {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        Pin::new(&mut self.recv).poll_read(cx, buf)
    }
}

impl AsyncWrite for QuicBiStream {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        match Pin::new(&mut self.send).poll_write(cx, buf) {
            Poll::Ready(Ok(n)) => Poll::Ready(Ok(n)),
            Poll::Ready(Err(e)) => Poll::Ready(Err(io::Error::other(e))),
            Poll::Pending => Poll::Pending,
        }
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.send).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.send).poll_shutdown(cx)
    }
}

/// Cached in-memory Tier-2 Zero-SSH Resume credential held by local `aimd`.
#[derive(Debug, Clone)]
pub struct CachedResumeCredential {
    pub remote_addr: SocketAddr,
    pub cert_sha256: String,
    pub resume_token: String,
    pub expires_at: Instant,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
enum AuthHello {
    Bootstrap {
        bootstrap_token: String,
        client_pubkey_hex: String,
    },
    Resume {
        resume_token: String,
        timestamp_ms: u64,
        sig_hex: String,
    },
}

#[derive(Debug, Serialize, Deserialize)]
struct AuthWelcome {
    ok: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    resume_token: Option<String>,
    #[serde(default)]
    expires_in_secs: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    error: Option<String>,
}

fn hex_encode(bytes: &[u8]) -> String {
    let mut s = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        s.push_str(&format!("{b:02x}"));
    }
    s
}

fn hex_decode(s: &str) -> Option<Vec<u8>> {
    if !s.len().is_multiple_of(2) {
        return None;
    }
    let mut out = Vec::with_capacity(s.len() / 2);
    for &[hi_b, lo_b] in s.as_bytes().as_chunks::<2>().0 {
        let hi = (hi_b as char).to_digit(16)?;
        let lo = (lo_b as char).to_digit(16)?;
        out.push(((hi << 4) | lo) as u8);
    }
    Some(out)
}

fn random_token_hex() -> String {
    let mut buf = [0u8; 32];
    OsRng.fill_bytes(&mut buf);
    hex_encode(&buf)
}

fn token_key(token: &str) -> [u8; 32] {
    *blake3::hash(token.as_bytes()).as_bytes()
}

/// Non-reversible 8-char identifier safe for audit logs (never logs raw tokens).
pub fn token_audit_id(token: &str) -> String {
    let hex = blake3::hash(token.as_bytes()).to_hex();
    hex[..8].to_owned()
}

fn ct_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (&x, &y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

fn resume_sign_message(resume_token: &str, timestamp_ms: u64) -> Vec<u8> {
    format!("aim-roam-resume-v1:{resume_token}:{timestamp_ms}").into_bytes()
}

async fn write_auth_json<W: AsyncWriteExt + Unpin, T: Serialize>(
    w: &mut W,
    msg: &T,
) -> io::Result<()> {
    let bytes = serde_json::to_vec(msg).map_err(io::Error::other)?;
    if bytes.len() > MAX_AUTH_FRAME_BYTES {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "auth frame too large",
        ));
    }
    let header = (bytes.len() as u32).to_be_bytes();
    w.write_all(&header).await?;
    w.write_all(&bytes).await?;
    w.flush().await?;
    Ok(())
}

async fn read_auth_json<R: AsyncReadExt + Unpin, T: for<'de> Deserialize<'de>>(
    r: &mut R,
) -> io::Result<T> {
    let mut header = [0u8; 4];
    r.read_exact(&mut header).await?;
    let len = u32::from_be_bytes(header) as usize;
    if len == 0 || len > MAX_AUTH_FRAME_BYTES {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("invalid auth frame length {len}"),
        ));
    }
    let mut buf = vec![0u8; len];
    r.read_exact(&mut buf).await?;
    serde_json::from_slice(&buf).map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))
}

// ============================================================================
// Server side (inside remote `aimd`)
// ============================================================================

struct BootstrapEntry {
    raw_token: String,
    expires_at: Instant,
}

struct ResumeEntry {
    raw_token: String,
    client_pubkey: VerifyingKey,
    expires_at: Instant,
}

struct ActiveQuicEndpoint {
    endpoint: Endpoint,
    port: u16,
    cert_sha256: String,
    accept_task: tokio::task::JoinHandle<()>,
}

struct QuicServerInner {
    active: Option<ActiveQuicEndpoint>,
    bootstrap_tokens: HashMap<[u8; 32], BootstrapEntry>,
    resume_credentials: HashMap<[u8; 32], ResumeEntry>,
    active_conns: HashMap<usize, Connection>,
    failed_auth_by_ip: HashMap<IpAddr, VecDeque<Instant>>,
}

/// Manages the on-demand QUIC UDP endpoint and in-memory auth credentials inside `aimd`.
pub struct QuicServerManager {
    inner: Mutex<QuicServerInner>,
}

impl Default for QuicServerManager {
    fn default() -> Self {
        Self::new()
    }
}

impl QuicServerManager {
    pub fn new() -> Self {
        Self {
            inner: Mutex::new(QuicServerInner {
                active: None,
                bootstrap_tokens: HashMap::new(),
                resume_credentials: HashMap::new(),
                active_conns: HashMap::new(),
                failed_auth_by_ip: HashMap::new(),
            }),
        }
    }

    /// Ensures the QUIC UDP endpoint is listening and mints a fresh single-use
    /// bootstrap token (called by owner-only `remote.issue_ticket`).
    pub fn issue_ticket(
        self: &Arc<Self>,
        state: Arc<ServerState>,
        requested_port: Option<u16>,
        ttl_secs: Option<u64>,
    ) -> Result<RemoteIssueTicketResult, String> {
        let ttl = ttl_secs
            .unwrap_or(DEFAULT_BOOTSTRAP_TTL_SECS)
            .clamp(15, 900);

        let (port, cert_sha256) = {
            let mut guard = self.inner.lock().expect("quic server lock poisoned");
            purge_expired(&mut guard);

            if let Some(ref active) = guard.active {
                (active.port, active.cert_sha256.clone())
            } else {
                let (endpoint, port, cert_sha256) = start_quic_endpoint(requested_port)?;
                let ep_clone = endpoint.clone();
                let mgr = Arc::clone(self);
                let accept_task = tokio::spawn(async move {
                    accept_loop(ep_clone, mgr, state).await;
                });
                guard.active = Some(ActiveQuicEndpoint {
                    endpoint,
                    port,
                    cert_sha256: cert_sha256.clone(),
                    accept_task,
                });
                (port, cert_sha256)
            }
        };

        let bootstrap_token = random_token_hex();
        let key = token_key(&bootstrap_token);
        {
            let mut guard = self.inner.lock().expect("quic server lock poisoned");
            guard.bootstrap_tokens.insert(
                key,
                BootstrapEntry {
                    raw_token: bootstrap_token.clone(),
                    expires_at: Instant::now() + Duration::from_secs(ttl),
                },
            );
        }

        Ok(RemoteIssueTicketResult {
            protocol_version: PROTOCOL_VERSION,
            server_version: env!("CARGO_PKG_VERSION").to_owned(),
            os: std::env::consts::OS.to_owned(),
            arch: std::env::consts::ARCH.to_owned(),
            linger_enabled: detect_linux_linger(),
            quic_port: port,
            remote_addrs: discover_local_interface_ips(),
            cert_spki_sha256: cert_sha256,
            bootstrap_token,
            expires_in_secs: ttl,
        })
    }

    /// Closes all active QUIC connections and revokes all bootstrap tokens and
    /// 24h Resume Credentials immediately.
    pub fn revoke_all(&self) -> RemoteRevokeAllResult {
        let mut guard = self.inner.lock().expect("quic server lock poisoned");
        let revoked_credentials = guard.bootstrap_tokens.len() + guard.resume_credentials.len();
        guard.bootstrap_tokens.clear();
        guard.resume_credentials.clear();
        let revoked_connections = guard.active_conns.len();
        for (_, conn) in guard.active_conns.drain() {
            conn.close(0u32.into(), b"revoked by owner");
        }
        if let Some(active) = guard.active.take() {
            active.accept_task.abort();
            active.endpoint.close(0u32.into(), b"revoked by owner");
        }
        RemoteRevokeAllResult {
            revoked_connections,
            revoked_credentials,
        }
    }

    fn is_rate_limited(&self, ip: IpAddr) -> bool {
        let mut guard = self.inner.lock().expect("quic server lock poisoned");
        let now = Instant::now();
        let q = guard.failed_auth_by_ip.entry(ip).or_default();
        while let Some(&front) = q.front() {
            if now.duration_since(front) > AUTH_RATE_LIMIT_WINDOW {
                q.pop_front();
            } else {
                break;
            }
        }
        q.len() >= AUTH_RATE_LIMIT_MAX_FAILURES
    }

    fn record_auth_failure(&self, ip: IpAddr) {
        let mut guard = self.inner.lock().expect("quic server lock poisoned");
        let now = Instant::now();
        let q = guard.failed_auth_by_ip.entry(ip).or_default();
        while let Some(&front) = q.front() {
            if now.duration_since(front) > AUTH_RATE_LIMIT_WINDOW {
                q.pop_front();
            } else {
                break;
            }
        }
        q.push_back(now);
    }

    fn verify_and_mint_resume(&self, hello: AuthHello) -> Result<(String, String), String> {
        let mut guard = self.inner.lock().expect("quic server lock poisoned");
        purge_expired(&mut guard);

        match hello {
            AuthHello::Bootstrap {
                bootstrap_token,
                client_pubkey_hex,
            } => {
                let key = token_key(&bootstrap_token);
                let Some(entry) = guard.bootstrap_tokens.remove(&key) else {
                    return Err("invalid or expired bootstrap token".to_owned());
                };
                if !ct_eq(entry.raw_token.as_bytes(), bootstrap_token.as_bytes()) {
                    return Err("bootstrap token mismatch".to_owned());
                }
                let pk_bytes = hex_decode(&client_pubkey_hex)
                    .filter(|b| b.len() == 32)
                    .ok_or_else(|| "invalid client Ed25519 public key".to_owned())?;
                let pk_arr: [u8; 32] = pk_bytes.try_into().map_err(|_| "invalid pubkey length")?;
                let client_pubkey = VerifyingKey::from_bytes(&pk_arr)
                    .map_err(|e| format!("invalid Ed25519 public key: {e}"))?;

                let resume_token = random_token_hex();
                let rkey = token_key(&resume_token);
                let tid = token_audit_id(&bootstrap_token);
                guard.resume_credentials.insert(
                    rkey,
                    ResumeEntry {
                        raw_token: resume_token.clone(),
                        client_pubkey,
                        expires_at: Instant::now()
                            + Duration::from_secs(RESUME_CREDENTIAL_TTL_SECS),
                    },
                );
                Ok((resume_token, tid))
            }
            AuthHello::Resume {
                resume_token,
                timestamp_ms,
                sig_hex,
            } => {
                let server_now = now_ms();
                if server_now.abs_diff(timestamp_ms) > RESUME_CLOCK_SKEW_MS {
                    return Err("resume timestamp outside ±60s window".to_owned());
                }
                let key = token_key(&resume_token);
                let Some(entry) = guard.resume_credentials.get(&key) else {
                    return Err("unknown or expired resume credential".to_owned());
                };
                if !ct_eq(entry.raw_token.as_bytes(), resume_token.as_bytes()) {
                    return Err("resume token mismatch".to_owned());
                }
                let sig_bytes = hex_decode(&sig_hex)
                    .filter(|b| b.len() == 64)
                    .ok_or_else(|| "invalid Ed25519 signature encoding".to_owned())?;
                let sig_arr: [u8; 64] = sig_bytes.try_into().map_err(|_| "invalid sig length")?;
                let sig = Signature::from_bytes(&sig_arr);
                let msg = resume_sign_message(&resume_token, timestamp_ms);
                entry
                    .client_pubkey
                    .verify(&msg, &sig)
                    .map_err(|_| "resume Ed25519 signature verification failed".to_owned())?;

                // Rotate the resume token on every successful resume (24h sliding TTL).
                let client_pubkey = entry.client_pubkey;
                guard.resume_credentials.remove(&key);
                let new_resume_token = random_token_hex();
                let new_key = token_key(&new_resume_token);
                let tid = token_audit_id(&resume_token);
                guard.resume_credentials.insert(
                    new_key,
                    ResumeEntry {
                        raw_token: new_resume_token.clone(),
                        client_pubkey,
                        expires_at: Instant::now()
                            + Duration::from_secs(RESUME_CREDENTIAL_TTL_SECS),
                    },
                );
                Ok((new_resume_token, tid))
            }
        }
    }

    fn register_conn(&self, conn: Connection) -> usize {
        let id = conn.stable_id();
        let mut guard = self.inner.lock().expect("quic server lock poisoned");
        guard.active_conns.insert(id, conn);
        id
    }

    fn unregister_conn(&self, id: usize) {
        let mut guard = self.inner.lock().expect("quic server lock poisoned");
        guard.active_conns.remove(&id);
    }
}

fn purge_expired(inner: &mut QuicServerInner) {
    let now = Instant::now();
    inner.bootstrap_tokens.retain(|_, v| v.expires_at > now);
    inner.resume_credentials.retain(|_, v| v.expires_at > now);
}

fn start_quic_endpoint(requested_port: Option<u16>) -> Result<(Endpoint, u16, String), String> {
    let key_pair = rcgen::KeyPair::generate_for(&rcgen::PKCS_ED25519)
        .map_err(|e| format!("failed to generate ephemeral Ed25519 key: {e}"))?;
    let mut params = rcgen::CertificateParams::new(vec!["aim-roam.local".to_owned()])
        .map_err(|e| format!("rcgen params error: {e}"))?;
    params.distinguished_name = rcgen::DistinguishedName::new();
    let cert = params
        .self_signed(&key_pair)
        .map_err(|e| format!("failed to self-sign ephemeral QUIC cert: {e}"))?;

    let cert_der = CertificateDer::from(cert.der().to_vec());
    let cert_sha256 = hex_encode(&Sha256::digest(cert_der.as_ref()));
    let key_der = PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(key_pair.serialize_der()));

    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let mut tls_cfg = rustls::ServerConfig::builder_with_provider(provider)
        .with_protocol_versions(&[&rustls::version::TLS13])
        .map_err(|e| format!("rustls server version config failed: {e}"))?
        .with_no_client_auth()
        .with_single_cert(vec![cert_der], key_der)
        .map_err(|e| format!("rustls server cert config failed: {e}"))?;
    tls_cfg.alpn_protocols = vec![ALPN_AIM_ROAM.to_vec()];

    let quic_crypto = quinn::crypto::rustls::QuicServerConfig::try_from(tls_cfg)
        .map_err(|e| format!("quinn server crypto config failed: {e}"))?;
    let mut server_cfg = ServerConfig::with_crypto(Arc::new(quic_crypto));
    let mut transport = TransportConfig::default();
    transport.max_idle_timeout(Some(
        SERVER_IDLE_TIMEOUT.try_into().expect("valid idle timeout"),
    ));
    transport.max_concurrent_bidi_streams(128u32.into());
    transport.max_concurrent_uni_streams(0u32.into());
    transport.keep_alive_interval(Some(Duration::from_secs(10)));
    server_cfg.transport_config(Arc::new(transport));

    let bind_addr = SocketAddr::new(
        IpAddr::V4(Ipv4Addr::UNSPECIFIED),
        requested_port.unwrap_or(0),
    );
    let endpoint = Endpoint::server(server_cfg, bind_addr)
        .map_err(|e| format!("failed to bind QUIC UDP socket on {bind_addr}: {e}"))?;
    let local_port = endpoint
        .local_addr()
        .map_err(|e| format!("failed to query QUIC local_addr: {e}"))?
        .port();
    Ok((endpoint, local_port, cert_sha256))
}

async fn accept_loop(endpoint: Endpoint, mgr: Arc<QuicServerManager>, state: Arc<ServerState>) {
    while let Some(incoming) = endpoint.accept().await {
        let remote_ip = incoming.remote_address().ip();
        if mgr.is_rate_limited(remote_ip) {
            incoming.refuse();
            continue;
        }
        let mgr_c = Arc::clone(&mgr);
        let state_c = Arc::clone(&state);
        tokio::spawn(async move {
            let Ok(conn) = incoming.await else {
                return;
            };
            handle_quic_connection(conn, mgr_c, state_c).await;
        });
    }
}

async fn handle_quic_connection(
    conn: Connection,
    mgr: Arc<QuicServerManager>,
    state: Arc<ServerState>,
) {
    let peer_ip = conn.remote_address().ip();
    // Enforce strict 2-second authentication timeout on the first bidi stream.
    let auth_result = tokio::time::timeout(AUTH_TIMEOUT, async {
        let (mut send, mut recv) = conn
            .accept_bi()
            .await
            .map_err(|e| format!("auth stream accept failed: {e}"))?;
        let hello: AuthHello = read_auth_json(&mut recv)
            .await
            .map_err(|e| format!("auth read failed: {e}"))?;
        match mgr.verify_and_mint_resume(hello) {
            Ok((resume_token, tid)) => {
                let welcome = AuthWelcome {
                    ok: true,
                    resume_token: Some(resume_token),
                    expires_in_secs: RESUME_CREDENTIAL_TTL_SECS,
                    error: None,
                };
                write_auth_json(&mut send, &welcome)
                    .await
                    .map_err(|e| format!("auth welcome write failed: {e}"))?;
                let _ = send.finish();
                Ok(tid)
            }
            Err(reason) => {
                let welcome = AuthWelcome {
                    ok: false,
                    resume_token: None,
                    expires_in_secs: 0,
                    error: Some(reason.clone()),
                };
                let _ = write_auth_json(&mut send, &welcome).await;
                let _ = send.finish();
                Err(reason)
            }
        }
    })
    .await;

    let token_id = match auth_result {
        Ok(Ok(tid)) => tid,
        Ok(Err(_)) | Err(_) => {
            mgr.record_auth_failure(peer_ip);
            conn.close(1u32.into(), b"unauthorized");
            return;
        }
    };

    state.audit.record_api_call(
        Some(crate::state::Principal::Owner),
        "remote.quic_authenticated",
        &serde_json::json!({ "peer_ip": peer_ip.to_string(), "token_id": token_id }),
        "ok",
    );

    let conn_id = mgr.register_conn(conn.clone());
    let uid = current_uid();
    while let Ok((send, recv)) = conn.accept_bi().await {
        let st = Arc::clone(&state);
        tokio::spawn(async move {
            let stream = QuicBiStream::new(recv, send);
            let _ = handle_owner_stream(stream, st, uid).await;
        });
    }
    mgr.unregister_conn(conn_id);
}

/// Discovers non-link-local IPv4 addresses bound on this host via `getifaddrs`,
/// filtering container/VM bridge interfaces (`docker*`, `br-*`, `virbr*`, `veth*`,
/// `cni*`, `flannel*`, `podman*`, `kraft*`) and placing public + Tailscale
/// (`100.64.0.0/10`) addresses first.
fn discover_local_interface_ips() -> Vec<String> {
    let mut preferred = Vec::new();
    let mut fallback = Vec::new();
    let mut ifap: *mut libc::ifaddrs = std::ptr::null_mut();
    if unsafe { libc::getifaddrs(&mut ifap) } != 0 || ifap.is_null() {
        return preferred;
    }
    let mut cur = ifap;
    while !cur.is_null() {
        let ifa = unsafe { &*cur };
        if !ifa.ifa_addr.is_null() {
            let family = unsafe { (*ifa.ifa_addr).sa_family } as i32;
            if family == libc::AF_INET {
                let if_name = if !ifa.ifa_name.is_null() {
                    unsafe { std::ffi::CStr::from_ptr(ifa.ifa_name) }
                        .to_string_lossy()
                        .into_owned()
                } else {
                    String::new()
                };
                let is_virtual_bridge = if_name.starts_with("docker")
                    || if_name.starts_with("br-")
                    || if_name.starts_with("virbr")
                    || if_name.starts_with("veth")
                    || if_name.starts_with("cni")
                    || if_name.starts_with("flannel")
                    || if_name.starts_with("podman")
                    || if_name.starts_with("kraft");
                if !is_virtual_bridge {
                    let sin = unsafe { &*(ifa.ifa_addr as *const libc::sockaddr_in) };
                    let ip = Ipv4Addr::from(u32::from_be(sin.sin_addr.s_addr));
                    if !ip.is_loopback() && !ip.is_link_local() && !ip.is_unspecified() {
                        let s = ip.to_string();
                        let o = ip.octets();
                        let is_tailscale = o[0] == 100 && (64..=127).contains(&o[1]);
                        let target = if is_tailscale || !ip.is_private() {
                            &mut preferred
                        } else {
                            &mut fallback
                        };
                        if !target.contains(&s) {
                            target.push(s);
                        }
                    }
                }
            }
        }
        cur = ifa.ifa_next;
    }
    unsafe { libc::freeifaddrs(ifap) };
    preferred.extend(fallback);
    preferred
}

// ============================================================================
// Client side (inside local `aimd` Edge Hub)
// ============================================================================

#[derive(Debug)]
struct PinnedCertVerifier {
    expected_sha256: [u8; 32],
    provider: Arc<rustls::crypto::CryptoProvider>,
}

impl ServerCertVerifier for PinnedCertVerifier {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp_response: &[u8],
        _now: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        let actual = Sha256::digest(end_entity.as_ref());
        if ct_eq(actual.as_slice(), &self.expected_sha256) {
            Ok(ServerCertVerified::assertion())
        } else {
            Err(rustls::Error::InvalidCertificate(
                rustls::CertificateError::BadSignature,
            ))
        }
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls12_signature(
            message,
            cert,
            dss,
            &self.provider.signature_verification_algorithms,
        )
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls13_signature(
            message,
            cert,
            dss,
            &self.provider.signature_verification_algorithms,
        )
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.provider
            .signature_verification_algorithms
            .supported_schemes()
    }
}

fn build_pinned_client_config(expected_sha256_hex: &str) -> Result<ClientConfig, String> {
    let bytes = hex_decode(expected_sha256_hex)
        .filter(|b| b.len() == 32)
        .ok_or_else(|| "invalid pinned cert SHA-256 hex".to_owned())?;
    let expected_sha256: [u8; 32] = bytes.try_into().map_err(|_| "invalid sha256 length")?;

    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let verifier = Arc::new(PinnedCertVerifier {
        expected_sha256,
        provider: Arc::clone(&provider),
    });

    let mut tls_cfg = rustls::ClientConfig::builder_with_provider(provider)
        .with_protocol_versions(&[&rustls::version::TLS13])
        .map_err(|e| format!("rustls client version config failed: {e}"))?
        .dangerous()
        .with_custom_certificate_verifier(verifier)
        .with_no_client_auth();
    tls_cfg.alpn_protocols = vec![ALPN_AIM_ROAM.to_vec()];

    let quic_crypto = quinn::crypto::rustls::QuicClientConfig::try_from(tls_cfg)
        .map_err(|e| format!("quinn client crypto config failed: {e}"))?;
    let mut cfg = ClientConfig::new(Arc::new(quic_crypto));
    let mut transport = TransportConfig::default();
    transport.keep_alive_interval(Some(CLIENT_KEEPALIVE));
    transport.max_idle_timeout(Some(
        CLIENT_IDLE_TIMEOUT.try_into().expect("valid idle timeout"),
    ));
    cfg.transport_config(Arc::new(transport));
    Ok(cfg)
}

/// Active client-side QUIC roaming connection to one remote `aimd`.
pub struct QuicTransport {
    endpoint: Endpoint,
    conn: Connection,
    remote_addr: SocketAddr,
    cert_sha256: String,
}

impl QuicTransport {
    /// Connects to `remote_addr`, verifies the pinned cert SHA-256, authenticates
    /// with the SSH-minted `bootstrap_token`, and returns `(transport, CachedResumeCredential)`.
    pub async fn connect_bootstrap(
        remote_addr: SocketAddr,
        cert_sha256: &str,
        bootstrap_token: &str,
        client_key: &SigningKey,
        timeout: Duration,
    ) -> Result<(Arc<Self>, CachedResumeCredential), String> {
        let client_pubkey_hex = hex_encode(client_key.verifying_key().as_bytes());
        let hello = AuthHello::Bootstrap {
            bootstrap_token: bootstrap_token.to_owned(),
            client_pubkey_hex,
        };
        Self::connect_with_hello(remote_addr, cert_sha256, hello, timeout).await
    }

    /// **Tier-2 Zero-SSH QUIC Resume:** reconnects directly to a cached remote
    /// endpoint after long sleep/NAT expiry using the in-memory `ResumeCredential`
    /// without invoking SSH.
    pub async fn connect_resume(
        cred: &CachedResumeCredential,
        client_key: &SigningKey,
        timeout: Duration,
    ) -> Result<(Arc<Self>, CachedResumeCredential), String> {
        if Instant::now() >= cred.expires_at {
            return Err("cached resume credential expired".to_owned());
        }
        let timestamp_ms = now_ms();
        let msg = resume_sign_message(&cred.resume_token, timestamp_ms);
        let sig = client_key.sign(&msg);
        let hello = AuthHello::Resume {
            resume_token: cred.resume_token.clone(),
            timestamp_ms,
            sig_hex: hex_encode(&sig.to_bytes()),
        };
        Self::connect_with_hello(cred.remote_addr, &cred.cert_sha256, hello, timeout).await
    }

    async fn connect_with_hello(
        remote_addr: SocketAddr,
        cert_sha256: &str,
        hello: AuthHello,
        timeout: Duration,
    ) -> Result<(Arc<Self>, CachedResumeCredential), String> {
        let client_cfg = build_pinned_client_config(cert_sha256)?;
        let bind_addr = match remote_addr {
            SocketAddr::V4(_) => SocketAddr::new(IpAddr::V4(Ipv4Addr::UNSPECIFIED), 0),
            SocketAddr::V6(_) => SocketAddr::new(IpAddr::V6(std::net::Ipv6Addr::UNSPECIFIED), 0),
        };
        let mut endpoint = Endpoint::client(bind_addr)
            .map_err(|e| format!("failed to bind local QUIC client socket: {e}"))?;
        endpoint.set_default_client_config(client_cfg);

        let connecting = endpoint
            .connect(remote_addr, "aim-roam.local")
            .map_err(|e| format!("QUIC connect setup failed for {remote_addr}: {e}"))?;

        let (conn, welcome) = tokio::time::timeout(timeout, async {
            let conn = connecting
                .await
                .map_err(|e| format!("QUIC handshake failed to {remote_addr}: {e}"))?;
            let (mut send, mut recv) = conn
                .open_bi()
                .await
                .map_err(|e| format!("QUIC auth stream open failed: {e}"))?;
            write_auth_json(&mut send, &hello)
                .await
                .map_err(|e| format!("QUIC auth write failed: {e}"))?;
            let _ = send.finish();
            let welcome: AuthWelcome = read_auth_json(&mut recv)
                .await
                .map_err(|e| format!("QUIC auth welcome read failed: {e}"))?;
            if !welcome.ok {
                return Err(format!(
                    "QUIC auth rejected: {}",
                    welcome.error.unwrap_or_else(|| "unauthorized".to_owned())
                ));
            }
            Ok::<_, String>((conn, welcome))
        })
        .await
        .map_err(|_| format!("QUIC connect timed out to {remote_addr}"))??;

        let resume_token = welcome
            .resume_token
            .ok_or_else(|| "remote QUIC server omitted resume token".to_owned())?;
        let resume_cred = CachedResumeCredential {
            remote_addr,
            cert_sha256: cert_sha256.to_owned(),
            resume_token,
            expires_at: Instant::now() + Duration::from_secs(welcome.expires_in_secs.max(60)),
        };

        Ok((
            Arc::new(Self {
                endpoint,
                conn,
                remote_addr,
                cert_sha256: cert_sha256.to_owned(),
            }),
            resume_cred,
        ))
    }

    /// Opens an independent QUIC bidirectional stream (zero head-of-line blocking).
    pub async fn open_stream(&self) -> io::Result<QuicBiStream> {
        let (send, recv) = self
            .conn
            .open_bi()
            .await
            .map_err(|e| io::Error::new(io::ErrorKind::BrokenPipe, e))?;
        Ok(QuicBiStream::new(recv, send))
    }

    /// **Tier-1 RFC 9000 Connection Migration:** rebinds the local UDP socket to
    /// a fresh OS socket/port so active QUIC connections seamlessly migrate across
    /// Wi-Fi ↔ 5G / VPN / wake transitions with zero dropped panes.
    pub fn migrate_socket(&self) -> io::Result<()> {
        let bind_addr = match self.remote_addr {
            SocketAddr::V4(_) => SocketAddr::new(IpAddr::V4(Ipv4Addr::UNSPECIFIED), 0),
            SocketAddr::V6(_) => SocketAddr::new(IpAddr::V6(std::net::Ipv6Addr::UNSPECIFIED), 0),
        };
        let fresh = UdpSocket::bind(bind_addr)?;
        self.endpoint.rebind(fresh)?;
        Ok(())
    }

    pub fn local_port(&self) -> Option<u16> {
        self.endpoint.local_addr().ok().map(|a| a.port())
    }

    pub fn remote_addr(&self) -> SocketAddr {
        self.remote_addr
    }

    pub fn cert_sha256(&self) -> &str {
        &self.cert_sha256
    }

    pub fn rtt_ms(&self) -> Option<u32> {
        Some(self.conn.rtt().as_millis().min(u128::from(u32::MAX)) as u32)
    }

    pub fn is_closed(&self) -> bool {
        self.conn.close_reason().is_some()
    }

    pub fn close(&self) {
        self.conn.close(0u32.into(), b"client disconnect");
        self.endpoint.close(0u32.into(), b"client disconnect");
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bootstrap_token_is_single_use_and_resume_rotates_and_revokes() {
        let mgr = QuicServerManager::new();
        let tok = random_token_hex();
        let key = token_key(&tok);
        {
            let mut g = mgr.inner.lock().unwrap();
            g.bootstrap_tokens.insert(
                key,
                BootstrapEntry {
                    raw_token: tok.clone(),
                    expires_at: Instant::now() + Duration::from_secs(60),
                },
            );
        }

        let signing_key = SigningKey::generate(&mut OsRng);
        let pub_hex = hex_encode(signing_key.verifying_key().as_bytes());

        // First bootstrap succeeds and returns a 24h resume token.
        let (resume1, _) = mgr
            .verify_and_mint_resume(AuthHello::Bootstrap {
                bootstrap_token: tok.clone(),
                client_pubkey_hex: pub_hex.clone(),
            })
            .unwrap();

        // Replay of single-use bootstrap token MUST fail.
        assert!(
            mgr.verify_and_mint_resume(AuthHello::Bootstrap {
                bootstrap_token: tok,
                client_pubkey_hex: pub_hex,
            })
            .is_err()
        );

        // Signed Tier-2 resume succeeds and rotates to resume2.
        let ts = now_ms();
        let sig = signing_key.sign(&resume_sign_message(&resume1, ts));
        let (resume2, _) = mgr
            .verify_and_mint_resume(AuthHello::Resume {
                resume_token: resume1.clone(),
                timestamp_ms: ts,
                sig_hex: hex_encode(&sig.to_bytes()),
            })
            .unwrap();
        assert_ne!(resume1, resume2);

        // Old rotated resume1 is rejected.
        let sig_old = signing_key.sign(&resume_sign_message(&resume1, ts));
        assert!(
            mgr.verify_and_mint_resume(AuthHello::Resume {
                resume_token: resume1,
                timestamp_ms: ts,
                sig_hex: hex_encode(&sig_old.to_bytes()),
            })
            .is_err()
        );

        // Revoke all clears resume2.
        let rev = mgr.revoke_all();
        assert_eq!(rev.revoked_credentials, 1);
        let sig2 = signing_key.sign(&resume_sign_message(&resume2, ts));
        assert!(
            mgr.verify_and_mint_resume(AuthHello::Resume {
                resume_token: resume2,
                timestamp_ms: ts,
                sig_hex: hex_encode(&sig2.to_bytes()),
            })
            .is_err()
        );
    }
}
