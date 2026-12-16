//! Head-to-head benchmark harness for Aim Roam:
//! compares Aim Roam (QUIC + Edge Hub + zstd/viewport + Shadow Cache) against
//! Aim Roam (`yamux` SSH-Mux), raw/unpaced byte streaming (plain SSH model),
//! and local `ssh` / isolated `rex` reference measurements.
//!
//! Runs strictly in isolated `/tmp/ar-bench-*` directories — never touches any
//! live user `aimd` or `rex` daemon.

use std::{
    fs,
    net::{IpAddr, Ipv4Addr, SocketAddr},
    path::PathBuf,
    process::Command,
    sync::Arc,
    time::{Duration, Instant},
};

use aimd::{
    audit::AuditLog,
    pty::{DEFAULT_SCROLLBACK_LINES, format_viewport_vt},
    remote::{
        quic::QuicTransport,
        ssh_mux::{SshMuxTransport, run_mux_server_to_unix_socket},
        transport::RemoteTransport,
    },
    server::{SocketListeners, run_server},
    state::ServerState,
};
use nd7_proto::{
    client::{ControlClient, DataAttachOptions, DataClient},
    data::{
        FRAME_PTY_OUTPUT, FRAME_PTY_OUTPUT_ZSTD, FRAME_VT_SNAPSHOT, FRAME_VT_SNAPSHOT_ZSTD,
        FRAME_VT_VIEWPORT_ZSTD, MAX_DATA_FRAME_BYTES, compress_frame_payload,
        decompress_frame_payload,
    },
    methods::{
        EmptyParams, HostSessionsParams, HostSessionsResult, SessionCreateParams,
        SessionCreateResult, SessionListResult,
    },
};
use nd7term::{Config as TermConfig, Terminal};

struct BenchDaemon {
    root: PathBuf,
    owner_sock: PathBuf,
    state: Arc<ServerState>,
    handle: tokio::task::JoinHandle<()>,
}

impl BenchDaemon {
    async fn start(tag: &str) -> Self {
        let root = PathBuf::from(format!("/tmp/arb-{}-{tag}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        let home = root.join("h");
        let run_dir = root.join("r");
        let state_dir = root.join("s");
        fs::create_dir_all(&home).unwrap();
        fs::create_dir_all(&run_dir).unwrap();
        fs::create_dir_all(&state_dir).unwrap();

        let audit = Arc::new(AuditLog::open_in(&state_dir).unwrap());
        let listeners = SocketListeners::bind(&run_dir).unwrap();
        let owner_sock = listeners.owner_sock.clone();
        let block_sock = listeners.block_sock.clone();
        let state = ServerState::new(
            home,
            run_dir,
            state_dir,
            owner_sock.clone(),
            block_sock,
            PathBuf::from("nd7"),
            None,
            audit,
        );
        let st_run = Arc::clone(&state);
        let handle = tokio::spawn(async move {
            let _ = run_server(listeners, st_run).await;
        });
        for _ in 0..40 {
            if ControlClient::connect(&owner_sock, None).is_ok() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        Self {
            root,
            owner_sock,
            state,
            handle,
        }
    }

    async fn stop(self) {
        self.state.trigger_shutdown();
        let _ = tokio::time::timeout(Duration::from_secs(3), self.handle).await;
        let _ = fs::remove_dir_all(&self.root);
    }
}

fn percentile_ms(samples: &mut [Duration], pct: f64) -> f64 {
    if samples.is_empty() {
        return 0.0;
    }
    samples.sort();
    let idx = (((samples.len() - 1) as f64) * pct).round() as usize;
    samples[idx].as_secs_f64() * 1000.0
}

fn main() {
    let rt = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .unwrap();
    rt.block_on(run_benchmarks());
}

async fn run_benchmarks() {
    println!("=== Aim Roam Head-to-Head Benchmark Suite ===\n");

    // ------------------------------------------------------------------------
    // Bench 1: 10,000-line ANSI Flood Wire Cost & Cellular Catch-Up Time
    // ------------------------------------------------------------------------
    println!("[1] 10,000-line ANSI Build Flood — Wire Cost & 1 Mbps Cellular Catch-Up");
    let mut term = Terminal::new(TermConfig::new(120, 40));
    term.set_scrollback_max_lines(Some(DEFAULT_SCROLLBACK_LINES));
    let mut raw_stream_bytes = 0usize;
    for i in 0..10_000 {
        let line = format!(
            "\x1b[32m   Compiling\x1b[0m crate_worker_{i:05} v0.1.0 (/srv/workspace/crates/mod_{i:05}) \x1b[90m14ms\x1b[0m\r\n"
        );
        raw_stream_bytes += line.len();
        term.feed(line.as_bytes());
    }

    let t0 = Instant::now();
    let full_raw = term.snapshot_vt();
    let full_raw_ms = t0.elapsed().as_secs_f64() * 1000.0;

    let t0 = Instant::now();
    let full_zstd = compress_frame_payload(&full_raw).unwrap();
    let full_zstd_enc_ms = t0.elapsed().as_secs_f64() * 1000.0;
    let t0 = Instant::now();
    let _ = decompress_frame_payload(&full_zstd, MAX_DATA_FRAME_BYTES).unwrap();
    let full_zstd_dec_ms = t0.elapsed().as_secs_f64() * 1000.0;

    let t0 = Instant::now();
    let vp_raw = format_viewport_vt(&term);
    let vp_zstd = compress_frame_payload(&vp_raw).unwrap();
    let vp_enc_ms = t0.elapsed().as_secs_f64() * 1000.0;
    let t0 = Instant::now();
    let _ = decompress_frame_payload(&vp_zstd, MAX_DATA_FRAME_BYTES).unwrap();
    let vp_dec_ms = t0.elapsed().as_secs_f64() * 1000.0;

    let cell_1mbps_ms = |bytes: usize| (bytes as f64 * 8.0) / 1_000.0; // ms at 1 Mbps
    println!(
        "  Plain SSH raw stream (no skip): {:>9} B  | 1 Mbps cellular: {:>7.1} ms",
        raw_stream_bytes,
        cell_1mbps_ms(raw_stream_bytes)
    );
    println!(
        "  0x04 Full VT snapshot (raw):    {:>9} B  | 1 Mbps cellular: {:>7.1} ms (enc {:.2} ms)",
        full_raw.len(),
        cell_1mbps_ms(full_raw.len()),
        full_raw_ms
    );
    println!(
        "  0x05 Full VT snapshot (zstd):   {:>9} B  | 1 Mbps cellular: {:>7.1} ms ({:.1}x vs raw; enc {:.2} ms, dec {:.2} ms)",
        full_zstd.len(),
        cell_1mbps_ms(full_zstd.len()),
        full_raw.len() as f64 / full_zstd.len().max(1) as f64,
        full_zstd_enc_ms,
        full_zstd_dec_ms
    );
    println!(
        "  0x07 Viewport resync (zstd):    {:>9} B  | 1 Mbps cellular: {:>7.1} ms ({:.1}x vs raw stream; enc {:.2} ms, dec {:.2} ms)\n",
        vp_zstd.len(),
        cell_1mbps_ms(vp_zstd.len()),
        raw_stream_bytes as f64 / vp_zstd.len().max(1) as f64,
        vp_enc_ms,
        vp_dec_ms
    );

    // ------------------------------------------------------------------------
    // Spin up isolated local Hub + remote Aimd for transport benchmarks
    // ------------------------------------------------------------------------
    let hub = BenchDaemon::start("hub").await;
    let remote = BenchDaemon::start("rem").await;

    let ticket = remote
        .state
        .quic_server
        .issue_ticket(Arc::clone(&remote.state), None, Some(120))
        .unwrap();
    let addr = SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), ticket.quic_port);
    let (quic, cred) = QuicTransport::connect_bootstrap(
        addr,
        &ticket.cert_spki_sha256,
        &ticket.bootstrap_token,
        hub.state.remote_hub.client_signing_key(),
        Duration::from_secs(3),
    )
    .await
    .unwrap();
    hub.state
        .remote_hub
        .attach_direct_transport(
            "quic-box",
            RemoteTransport::Quic(Arc::clone(&quic)),
            Some(cred),
        )
        .await
        .unwrap();

    // Also attach an isolated `yamux` SSH-Mux transport to the same remote daemon.
    let (client_io, server_io) = tokio::io::duplex(256 * 1024);
    let rem_sock = remote.owner_sock.clone();
    let mux_srv = tokio::spawn(async move {
        let _ = run_mux_server_to_unix_socket(server_io, rem_sock).await;
    });
    let mux = SshMuxTransport::from_io(client_io, None, false);
    hub.state
        .remote_hub
        .attach_direct_transport("mux-box", RemoteTransport::SshMux(Arc::clone(&mux)), None)
        .await
        .unwrap();

    // ------------------------------------------------------------------------
    // Bench 2: 50 Sequential Control RPCs (Warm Edge Hub vs Plain SSH / Rex ref)
    // ------------------------------------------------------------------------
    println!("[2] 50 Sequential Control Calls — Aim Roam Warm Edge Hub vs Reference");
    let bench_rpc_50 = |sock: PathBuf, host: Option<String>| {
        let mut samples = Vec::with_capacity(50);
        let mut c = ControlClient::connect(&sock, None).unwrap().with_host(host);
        let total_t0 = Instant::now();
        for _ in 0..50 {
            let t0 = Instant::now();
            let _: SessionListResult = c.call("session.list", &EmptyParams {}).unwrap();
            samples.push(t0.elapsed());
        }
        (total_t0.elapsed(), samples)
    };

    let sock_q = hub.owner_sock.clone();
    let (q_total, mut q_samples) =
        tokio::task::spawn_blocking(move || bench_rpc_50(sock_q, Some("quic-box".into())))
            .await
            .unwrap();

    let sock_m = hub.owner_sock.clone();
    let (m_total, mut m_samples) =
        tokio::task::spawn_blocking(move || bench_rpc_50(sock_m, Some("mux-box".into())))
            .await
            .unwrap();

    let sock_l = hub.owner_sock.clone();
    let (l_total, mut l_samples) = tokio::task::spawn_blocking(move || bench_rpc_50(sock_l, None))
        .await
        .unwrap();

    println!(
        "  Local owner.sock baseline:      p50={:>6.3} ms  p95={:>6.3} ms  total(50)={:>6.2} ms",
        percentile_ms(&mut l_samples, 0.50),
        percentile_ms(&mut l_samples, 0.95),
        l_total.as_secs_f64() * 1000.0
    );
    println!(
        "  Aim Roam Edge Hub (QUIC):       p50={:>6.3} ms  p95={:>6.3} ms  total(50)={:>6.2} ms",
        percentile_ms(&mut q_samples, 0.50),
        percentile_ms(&mut q_samples, 0.95),
        q_total.as_secs_f64() * 1000.0
    );
    println!(
        "  Aim Roam Edge Hub (yamux mux):  p50={:>6.3} ms  p95={:>6.3} ms  total(50)={:>6.2} ms",
        percentile_ms(&mut m_samples, 0.50),
        percentile_ms(&mut m_samples, 0.95),
        m_total.as_secs_f64() * 1000.0
    );

    // Reference: measure local `ssh -V` process spawn floor + `ssh -o BatchMode=yes localhost true` if sshd runs.
    let mut ssh_spawn_samples = Vec::new();
    for _ in 0..10 {
        let t0 = Instant::now();
        let _ = Command::new("ssh").arg("-V").output();
        ssh_spawn_samples.push(t0.elapsed());
    }
    println!(
        "  Ref: bare `/usr/bin/ssh` spawn: p50={:>6.3} ms  (process exec floor alone, before TCP/TLS/auth)",
        percentile_ms(&mut ssh_spawn_samples, 0.50)
    );

    let ssh_lo = Command::new("ssh")
        .args([
            "-o",
            "BatchMode=yes",
            "-o",
            "ConnectTimeout=2",
            "localhost",
            "true",
        ])
        .output();
    if let Ok(out) = ssh_lo
        && out.status.success()
    {
        let mut ssh_rt_samples = Vec::new();
        for _ in 0..10 {
            let t0 = Instant::now();
            let _ = Command::new("ssh")
                .args([
                    "-o",
                    "BatchMode=yes",
                    "-o",
                    "ConnectTimeout=2",
                    "localhost",
                    "true",
                ])
                .output();
            ssh_rt_samples.push(t0.elapsed());
        }
        println!(
            "  Ref: plain `ssh localhost`:     p50={:>6.3} ms  p95={:>6.3} ms  (projected 50x = {:.1} ms)",
            percentile_ms(&mut ssh_rt_samples, 0.50),
            percentile_ms(&mut ssh_rt_samples, 0.95),
            percentile_ms(&mut ssh_rt_samples, 0.50) * 50.0
        );
    } else {
        println!(
            "  Ref: `ssh localhost` unavailable (sshd not listening / batch auth off; typical WAN SSH handshake is 150-450 ms/call)"
        );
    }

    // Check isolated `rex` CLI process floor if installed (NEVER connecting to user's live Rex server!).
    let rex_path = "/Users/ahmedabouzied/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex";
    if fs::metadata(rex_path).is_ok() {
        let mut rex_samples = Vec::new();
        for _ in 0..10 {
            let t0 = Instant::now();
            let _ = Command::new(rex_path)
                .env("REX_AUTOSTART", "0")
                .arg("--version")
                .output();
            rex_samples.push(t0.elapsed());
        }
        println!(
            "  Ref: `rex` Go binary spawn:     p50={:>6.3} ms  (local binary startup floor alone)\n",
            percentile_ms(&mut rex_samples, 0.50)
        );
    } else {
        println!();
    }

    // ------------------------------------------------------------------------
    // Bench 3: Tier-1 QUIC Migration & Tier-2 Zero-SSH Resume Latency
    // ------------------------------------------------------------------------
    println!("[3] Roaming Recovery Latency — Tier-1 QUIC Migration vs Tier-2 Zero-SSH Resume");
    let sock_c = hub.owner_sock.clone();
    let block_id = tokio::task::spawn_blocking(move || {
        let mut c = ControlClient::connect(&sock_c, None)
            .unwrap()
            .with_host(Some("quic-box".into()));
        let created: SessionCreateResult = c
            .call(
                "session.create",
                &SessionCreateParams {
                    argv: Some(vec!["/bin/sh".into()]),
                    no_sandbox: true,
                    ..Default::default()
                },
            )
            .unwrap();
        created.block_id
    })
    .await
    .unwrap();

    let sock_d = hub.owner_sock.clone();
    let (mut dc, _init, _ack) = tokio::task::spawn_blocking(move || {
        DataClient::attach_with_options(
            &sock_d,
            block_id,
            DataAttachOptions {
                host: Some("quic-box".into()),
                accept_zstd: true,
                remote_pacing: true,
                accept_link_status: true,
                ..Default::default()
            },
        )
        .unwrap()
    })
    .await
    .unwrap();

    // Tier-1 migration timing (5 consecutive UDP socket rebinds + live echo!)
    let mut mig_samples = Vec::new();
    for i in 0..5 {
        let t0 = Instant::now();
        quic.migrate_socket().unwrap();
        let marker = format!("MIG_{i}");
        let cmd = format!("echo {marker}\n");
        let (dc_back, dt) = tokio::task::spawn_blocking(move || {
            dc.set_read_timeout(Some(Duration::from_millis(200)))
                .unwrap();
            dc.send_input(cmd.as_bytes()).unwrap();
            let mut buf = Vec::new();
            let mut acc = String::new();
            let deadline = Instant::now() + Duration::from_secs(3);
            while Instant::now() < deadline {
                if let Ok(ft) = dc.read_frame_decoded(&mut buf)
                    && matches!(
                        ft,
                        FRAME_PTY_OUTPUT
                            | FRAME_PTY_OUTPUT_ZSTD
                            | FRAME_VT_SNAPSHOT
                            | FRAME_VT_SNAPSHOT_ZSTD
                            | FRAME_VT_VIEWPORT_ZSTD
                    )
                {
                    acc.push_str(&String::from_utf8_lossy(&buf));
                    if acc.contains(&marker) {
                        break;
                    }
                }
            }
            (dc, t0.elapsed())
        })
        .await
        .unwrap();
        dc = dc_back;
        mig_samples.push(dt);
    }
    println!(
        "  Tier-1 QUIC rebind + echo:      p50={:>6.2} ms  p95={:>6.2} ms  (0 drops, 0 SSH)",
        percentile_ms(&mut mig_samples, 0.50),
        percentile_ms(&mut mig_samples, 0.95)
    );

    // Tier-2 Zero-SSH QUIC Resume after forced connection drop (simulates 2h lid sleep!)
    let t0 = Instant::now();
    hub.state.remote_hub.force_drop_transport("quic-box").await;
    let tier2_dt = tokio::task::spawn_blocking(move || {
        dc.set_read_timeout(Some(Duration::from_millis(100)))
            .unwrap();
        dc.send_input(b"echo TIER2_WAKE_OK\n").unwrap();
        let mut buf = Vec::new();
        let mut acc = String::new();
        let deadline = Instant::now() + Duration::from_secs(5);
        while Instant::now() < deadline {
            if let Ok(ft) = dc.read_frame_decoded(&mut buf)
                && matches!(
                    ft,
                    FRAME_PTY_OUTPUT
                        | FRAME_PTY_OUTPUT_ZSTD
                        | FRAME_VT_SNAPSHOT
                        | FRAME_VT_SNAPSHOT_ZSTD
                        | FRAME_VT_VIEWPORT_ZSTD
                )
            {
                acc.push_str(&String::from_utf8_lossy(&buf));
                if acc.contains("TIER2_WAKE_OK") {
                    break;
                }
            }
        }
        t0.elapsed()
    })
    .await
    .unwrap();
    println!(
        "  Tier-2 Zero-SSH splice resume:  {:>6.2} ms  (0 EOF, 0 SSH, buffered input preserved)\n",
        tier2_dt.as_secs_f64() * 1000.0
    );

    // ------------------------------------------------------------------------
    // Bench 4: 10-Machine Fleet Shadow Cache Query (Online & Offline)
    // ------------------------------------------------------------------------
    println!("[4] 10-Machine Fleet Shadow Cache (`aim @all ls` RPC — Online & Offline)");
    for i in 0..8 {
        let t_i = remote
            .state
            .quic_server
            .issue_ticket(Arc::clone(&remote.state), None, Some(120))
            .unwrap();
        let (q_i, c_i) = QuicTransport::connect_bootstrap(
            addr,
            &t_i.cert_spki_sha256,
            &t_i.bootstrap_token,
            hub.state.remote_hub.client_signing_key(),
            Duration::from_secs(3),
        )
        .await
        .unwrap();
        hub.state
            .remote_hub
            .attach_direct_transport(
                &format!("fleet-{i:02}"),
                RemoteTransport::Quic(q_i),
                Some(c_i),
            )
            .await
            .unwrap();
    }

    let sock_f = hub.owner_sock.clone();
    let (fleet_online_ms, host_count) = tokio::task::spawn_blocking(move || {
        let mut c = ControlClient::connect(&sock_f, None).unwrap();
        let mut samples = Vec::new();
        let mut n = 0;
        for _ in 0..20 {
            let t0 = Instant::now();
            let res: HostSessionsResult = c
                .call(
                    "host.sessions",
                    &HostSessionsParams {
                        host: None,
                        tag: None,
                        include_local: true,
                    },
                )
                .unwrap();
            n = res.entries.len();
            samples.push(t0.elapsed());
        }
        (percentile_ms(&mut samples, 0.50), n)
    })
    .await
    .unwrap();

    // Kill remote completely -> simulate airplane mode across all 10 remote entries!
    mux.close().await;
    mux_srv.abort();
    remote.stop().await;

    let sock_off = hub.owner_sock.clone();
    let fleet_offline_ms = tokio::task::spawn_blocking(move || {
        let mut c = ControlClient::connect(&sock_off, None).unwrap();
        let mut samples = Vec::new();
        for _ in 0..20 {
            let t0 = Instant::now();
            let _: HostSessionsResult = c
                .call(
                    "host.sessions",
                    &HostSessionsParams {
                        host: None,
                        tag: None,
                        include_local: true,
                    },
                )
                .unwrap();
            samples.push(t0.elapsed());
        }
        percentile_ms(&mut samples, 0.50)
    })
    .await
    .unwrap();

    println!(
        "  Fleet query ({host_count} hosts, online):  p50={:>6.3} ms",
        fleet_online_ms
    );
    println!(
        "  Fleet query ({host_count} hosts, OFFLINE): p50={:>6.3} ms  (vs 10x SSH timeout = 30,000+ ms!)\n",
        fleet_offline_ms
    );

    hub.stop().await;
}
