//! Unified [`RemoteTransport`] abstraction, Smart Happy Eyeballs connector
//! (QUIC UDP vs. `yamux` SSH-stdio fallback), and sleep/wake + IP-change monitor.

use std::{
    io,
    net::{Ipv4Addr, SocketAddr},
    pin::Pin,
    sync::Arc,
    time::{Duration, Instant, SystemTime},
};

use ed25519_dalek::SigningKey;
use nd7_proto::methods::{HostTransportKind, RemoteIssueTicketResult};
use tokio::io::{AsyncRead, AsyncWrite};

use super::{
    bootstrap::{resolve_udp_candidates_async, run_ssh_bootstrap},
    quic::{CachedResumeCredential, QuicTransport},
    ssh_config::resolve_ssh_config_async,
    ssh_mux::SshMuxTransport,
};

/// Head start given to QUIC UDP before launching the `yamux` SSH-stdio fallback.
pub const HAPPY_EYEBALLS_QUIC_HEAD_START: Duration = Duration::from_millis(300);
/// Timeout for a cached Tier-2 Zero-SSH QUIC resume before falling back to SSH bootstrap.
pub const TIER2_RESUME_TIMEOUT: Duration = Duration::from_millis(450);

/// Marker trait for boxed bidirectional async byte streams opened over a remote transport.
pub trait RemoteByteStream: AsyncRead + AsyncWrite + Unpin + Send {}
impl<T: AsyncRead + AsyncWrite + Unpin + Send> RemoteByteStream for T {}

pub type BoxedStream = Pin<Box<dyn RemoteByteStream>>;

/// Active connection to one remote `aimd` over either QUIC (roaming fast-path)
/// or `yamux` over `ssh -T` (firewall / ProxyJump fallback).
#[derive(Clone)]
pub enum RemoteTransport {
    Quic(Arc<QuicTransport>),
    SshMux(Arc<SshMuxTransport>),
}

impl RemoteTransport {
    pub fn kind(&self) -> HostTransportKind {
        match self {
            RemoteTransport::Quic(_) => HostTransportKind::Quic,
            RemoteTransport::SshMux(_) => HostTransportKind::SshMux,
        }
    }

    pub async fn open_stream(&self) -> io::Result<BoxedStream> {
        match self {
            RemoteTransport::Quic(q) => Ok(Box::pin(q.open_stream().await?)),
            RemoteTransport::SshMux(m) => Ok(Box::pin(m.open_stream().await?)),
        }
    }

    pub fn rtt_ms(&self) -> Option<u32> {
        match self {
            RemoteTransport::Quic(q) => q.rtt_ms(),
            RemoteTransport::SshMux(m) => m.rtt_ms(),
        }
    }

    pub fn is_closed(&self) -> bool {
        match self {
            RemoteTransport::Quic(q) => q.is_closed(),
            RemoteTransport::SshMux(m) => m.is_closed(),
        }
    }

    /// Triggers Tier-1 QUIC UDP socket rebind (RFC 9000 connection migration)
    /// followed by a short end-to-end `server.version` reachability probe, or
    /// an immediate liveness ping on SSH-Mux.
    pub async fn probe_or_migrate(&self) -> io::Result<()> {
        const PROBE_TIMEOUT: Duration = Duration::from_secs(2);
        match self {
            RemoteTransport::Quic(q) => {
                if q.is_closed() {
                    return Err(io::Error::new(
                        io::ErrorKind::BrokenPipe,
                        "QUIC transport is closed",
                    ));
                }
                q.migrate_socket()?;
                tokio::time::timeout(PROBE_TIMEOUT, q.ping_once())
                    .await
                    .map_err(|_| {
                        io::Error::new(
                            io::ErrorKind::TimedOut,
                            "QUIC post-migration liveness probe timed out",
                        )
                    })??;
                Ok(())
            }
            RemoteTransport::SshMux(m) => {
                tokio::time::timeout(PROBE_TIMEOUT, m.ping_once())
                    .await
                    .map_err(|_| {
                        io::Error::new(
                            io::ErrorKind::TimedOut,
                            "SSH-Mux liveness probe timed out",
                        )
                    })??;
                Ok(())
            }
        }
    }

    pub async fn close(&self) {
        match self {
            RemoteTransport::Quic(q) => q.close(),
            RemoteTransport::SshMux(m) => m.close().await,
        }
    }
}

/// Outcome of establishing a remote connection.
pub struct ConnectOutcome {
    pub transport: RemoteTransport,
    pub resume_cred: Option<CachedResumeCredential>,
    pub udp_blocked: bool,
    pub bootstrap_info: Option<RemoteIssueTicketResult>,
}

/// Races UDP candidates using staggered Happy Eyeballs TLS handshakes first,
/// and transmits the single-use `bootstrap_token` ONLY on the single winning
/// connection so losing candidates can never consume the token or trigger
/// spurious server auth failures.
pub async fn race_quic_bootstrap(
    candidates: &[SocketAddr],
    cert_sha256: &str,
    bootstrap_token: &str,
    client_key: &SigningKey,
    timeout: Duration,
) -> Result<(Arc<QuicTransport>, CachedResumeCredential), String> {
    if candidates.is_empty() {
        return Err("no reachable UDP candidate addresses".to_owned());
    }
    let start = Instant::now();
    let mut join_set = tokio::task::JoinSet::new();
    for (idx, &addr) in candidates.iter().take(12).enumerate() {
        let cert = cert_sha256.to_owned();
        let stagger = Duration::from_millis((idx as u64).saturating_mul(25));
        join_set.spawn(async move {
            if !stagger.is_zero() {
                tokio::time::sleep(stagger).await;
            }
            let remaining = timeout.saturating_sub(stagger);
            if remaining.is_zero() {
                return Err(format!("QUIC connect timed out to {addr}"));
            }
            QuicTransport::connect_handshake_only(addr, &cert, remaining).await
        });
    }
    let mut last_err = "no QUIC candidate succeeded".to_owned();
    let mut winner = None;
    while let Some(res) = join_set.join_next().await {
        match res {
            Ok(Ok(pending)) => {
                winner = Some(pending);
                break;
            }
            Ok(Err(e)) => last_err = e,
            Err(e) => last_err = format!("QUIC task error: {e}"),
        }
    }
    // Abort and drop all losing handshake tasks immediately before authenticating.
    join_set.abort_all();
    while join_set.join_next().await.is_some() {}

    let Some(pending) = winner else {
        return Err(last_err);
    };
    let remaining = timeout
        .saturating_sub(start.elapsed())
        .max(Duration::from_millis(500));
    pending
        .authenticate_bootstrap(bootstrap_token, client_key, remaining)
        .await
}

/// Smart Happy Eyeballs connector:
/// 1. `ssh -G` check: if `ProxyJump`/`ProxyCommand` is active and no explicit
///    `quic_host` is configured, launches `SshMuxTransport` immediately in 0 ms.
/// 2. If a cached in-memory `ResumeCredential` exists (and UDP isn't known blocked
///    on the current network), tries **Tier-2 Zero-SSH QUIC Resume** first.
/// 3. If `udp_blocked_hint` is set on the current network, goes straight to `SshMux`.
/// 4. Otherwise runs one-shot SSH bootstrap (`aimd remote-accept`) and races
///    QUIC UDP candidates (300 ms head start) against `SshMux` fallback!
pub async fn connect_smart(
    ssh_target: &str,
    quic_port: Option<u16>,
    quic_host: Option<&str>,
    cached_resume: Option<&CachedResumeCredential>,
    udp_blocked_hint: bool,
    client_key: &SigningKey,
) -> Result<ConnectOutcome, String> {
    let resolved = resolve_ssh_config_async(ssh_target).await;

    // Fast-path 1: Tier-2 Zero-SSH QUIC Resume using cached 24h in-memory credential!
    // Even if SSH uses ProxyJump, direct QUIC (e.g. Tailscale/public IP) bypasses the
    // jump host completely with ~3-4x lower RTT!
    if !udp_blocked_hint
        && let Some(cred) = cached_resume
        && Instant::now() < cred.expires_at
        && let Ok((quic, rotated)) =
            QuicTransport::connect_resume(cred, client_key, TIER2_RESUME_TIMEOUT).await
    {
        return Ok(ConnectOutcome {
            transport: RemoteTransport::Quic(quic),
            resume_cred: Some(rotated),
            udp_blocked: false,
            bootstrap_info: None,
        });
    }

    // Fast-path 2: Known UDP-blocked network -> skip 300 ms race until network changes.
    if udp_blocked_hint {
        let mux = SshMuxTransport::connect_ssh(ssh_target).await?;
        return Ok(ConnectOutcome {
            transport: RemoteTransport::SshMux(mux),
            resume_cred: None,
            udp_blocked: true,
            bootstrap_info: None,
        });
    }

    // Step 4: One-shot SSH bootstrap + Happy Eyeballs QUIC vs SSH-Mux race.
    let ticket = match run_ssh_bootstrap(ssh_target, quic_port).await {
        Ok(t) => t,
        Err(boot_err) => {
            // If remote doesn't support `remote-accept` yet, still try `remote-stdio`.
            if let Ok(mux) = SshMuxTransport::connect_ssh(ssh_target).await {
                return Ok(ConnectOutcome {
                    transport: RemoteTransport::SshMux(mux),
                    resume_cred: None,
                    udp_blocked: true,
                    bootstrap_info: None,
                });
            }
            return Err(boot_err);
        }
    };

    let candidates = resolve_udp_candidates_async(&resolved, quic_host, &ticket).await;
    if candidates.is_empty() {
        let mux = SshMuxTransport::connect_ssh(ssh_target).await?;
        return Ok(ConnectOutcome {
            transport: RemoteTransport::SshMux(mux),
            resume_cred: None,
            udp_blocked: true,
            bootstrap_info: Some(ticket),
        });
    }

    let cert_pin = ticket.cert_spki_sha256.clone();
    let boot_tok = ticket.bootstrap_token.clone();
    let quic_fut = race_quic_bootstrap(
        &candidates,
        &cert_pin,
        &boot_tok,
        client_key,
        Duration::from_secs(3),
    );
    tokio::pin!(quic_fut);

    // Give QUIC a 300 ms head start (covers almost all LAN/Tailscale/regional WAN RTTs).
    tokio::select! {
        quic_res = &mut quic_fut => {
            if let Ok((quic, cred)) = quic_res {
                return Ok(ConnectOutcome {
                    transport: RemoteTransport::Quic(quic),
                    resume_cred: Some(cred),
                    udp_blocked: false,
                    bootstrap_info: Some(ticket),
                });
            }
            // QUIC failed fast -> immediately start SSH-Mux.
            let mux = SshMuxTransport::connect_ssh(ssh_target).await?;
            Ok(ConnectOutcome {
                transport: RemoteTransport::SshMux(mux),
                resume_cred: None,
                udp_blocked: true,
                bootstrap_info: Some(ticket),
            })
        }
        _ = tokio::time::sleep(HAPPY_EYEBALLS_QUIC_HEAD_START) => {
            // 300 ms elapsed without UDP reply: launch SSH-Mux in parallel while letting
            // QUIC keep racing in case the network simply has >300 ms RTT.
            let mux_fut = SshMuxTransport::connect_ssh(ssh_target);
            tokio::pin!(mux_fut);
            tokio::select! {
                quic_res = &mut quic_fut => {
                    if let Ok((quic, cred)) = quic_res {
                        return Ok(ConnectOutcome {
                            transport: RemoteTransport::Quic(quic),
                            resume_cred: Some(cred),
                            udp_blocked: false,
                            bootstrap_info: Some(ticket),
                        });
                    }
                    let mux = mux_fut.await?;
                    Ok(ConnectOutcome {
                        transport: RemoteTransport::SshMux(mux),
                        resume_cred: None,
                        udp_blocked: true,
                        bootstrap_info: Some(ticket),
                    })
                }
                mux_res = &mut mux_fut => {
                    match mux_res {
                        Ok(mux) => Ok(ConnectOutcome {
                            transport: RemoteTransport::SshMux(mux),
                            resume_cred: None,
                            udp_blocked: true,
                            bootstrap_info: Some(ticket),
                        }),
                        Err(mux_err) => match quic_fut.await {
                            Ok((quic, cred)) => Ok(ConnectOutcome {
                                transport: RemoteTransport::Quic(quic),
                                resume_cred: Some(cred),
                                udp_blocked: false,
                                bootstrap_info: Some(ticket),
                            }),
                            Err(quic_err) => Err(format!(
                                "both QUIC ({quic_err}) and SSH-Mux ({mux_err}) failed"
                            )),
                        },
                    }
                }
            }
        }
    }
}

/// Returns a deterministic fingerprint of the local host's active non-loopback IPv4
/// interface addresses so we detect Wi-Fi ↔ 5G ↔ VPN changes with zero private OS APIs.
pub fn local_network_fingerprint() -> Vec<Ipv4Addr> {
    let mut ips = Vec::new();
    let mut ifap: *mut libc::ifaddrs = std::ptr::null_mut();
    if unsafe { libc::getifaddrs(&mut ifap) } != 0 || ifap.is_null() {
        return ips;
    }
    let mut cur = ifap;
    while !cur.is_null() {
        let ifa = unsafe { &*cur };
        if !ifa.ifa_addr.is_null() {
            let family = unsafe { (*ifa.ifa_addr).sa_family } as i32;
            if family == libc::AF_INET {
                let sin = unsafe { &*(ifa.ifa_addr as *const libc::sockaddr_in) };
                let ip = Ipv4Addr::from(u32::from_be(sin.sin_addr.s_addr));
                if !ip.is_loopback() && !ip.is_link_local() && !ip.is_unspecified() {
                    ips.push(ip);
                }
            }
        }
        cur = ifa.ifa_next;
    }
    unsafe { libc::freeifaddrs(ifap) };
    ips.sort();
    ips.dedup();
    ips
}

/// Spawns a cross-platform sleep/wake + network-interface change watcher.
/// Invokes `on_change` whenever wall-clock jumps >3 s relative to monotonic time
/// (laptop lid wake) or the local IPv4 address set changes (Wi-Fi ↔ 5G ↔ VPN).
pub fn spawn_network_wake_watcher<F>(on_change: F) -> tokio::task::JoinHandle<()>
where
    F: Fn(&'static str) + Send + Sync + 'static,
{
    tokio::spawn(async move {
        let mut last_wall = SystemTime::now();
        let mut last_mono = Instant::now();
        let mut last_ips = local_network_fingerprint();
        let mut tick_count = 0u32;

        loop {
            tokio::time::sleep(Duration::from_secs(1)).await;
            let now_wall = SystemTime::now();
            let now_mono = Instant::now();
            let mono_elapsed = now_mono.duration_since(last_mono);
            let wall_elapsed = now_wall.duration_since(last_wall).unwrap_or(mono_elapsed);
            last_wall = now_wall;
            last_mono = now_mono;

            // Laptop sleep pauses monotonic time (or jumps wall clock ahead > 3 s).
            if wall_elapsed > mono_elapsed + Duration::from_secs(3)
                || mono_elapsed > Duration::from_secs(4)
            {
                last_ips = local_network_fingerprint();
                on_change("wake");
                continue;
            }

            tick_count = tick_count.wrapping_add(1);
            if tick_count.is_multiple_of(2) {
                let cur_ips = local_network_fingerprint();
                if cur_ips != last_ips {
                    last_ips = cur_ips;
                    on_change("network_change");
                }
            }
        }
    })
}
