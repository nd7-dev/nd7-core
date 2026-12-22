//! High-throughput fuzzing, chaos, and regression test suite for Aim Roam
//! (`crates/aimd/src/remote/*`) covering Batch F3 (`D3-1`..`D3-20`).
//!
//! Runs strictly in isolated temporary directories and in-memory / loopback
//! fixtures so it never touches any live user `aimd` or `~/.nd7/run`.

use std::{
    fs,
    future::poll_fn,
    net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr},
    path::PathBuf,
    sync::{
        Arc,
        atomic::{AtomicU64, AtomicUsize, Ordering},
    },
    time::{Duration, Instant},
};

use aimd::{
    audit::AuditLog,
    remote::{
        RemoteHub,
        bootstrap::{MAX_TICKET_REMOTE_ADDRS, resolve_udp_candidates},
        is_idempotent_rpc_method,
        quic::{MAX_TRACKED_AUTH_IPS, QuicServerManager, QuicTransport, compute_resume_expires_at},
        shadow::ShadowHostState,
        splicer::splice_bidirectional_once,
        ssh_config::{
            ResolvedSshTarget, normalize_request_host, parse_ssh_config_aliases,
            parse_ssh_g_output, validate_host_alias, validate_quic_host, validate_ssh_target,
        },
        ssh_mux::SshMuxTransport,
        transport::RemoteTransport,
    },
    server::{SocketListeners, run_server},
    state::ServerState,
};
use nd7_proto::{
    PROTOCOL_VERSION,
    client::ControlClient,
    control::{EventFrame, Request},
    data::{
        FRAME_INPUT, FRAME_PTY_OUTPUT, FRAME_PTY_OUTPUT_ZSTD, MAX_DATA_FRAME_BYTES,
        compress_frame_payload, decompress_frame_payload, encode_data_header,
    },
    id::SessionId,
    layout::{AgentAttentionState, SessionSummary},
    methods::{
        HostConnectionState, HostSessionsParams, RemoteIssueTicketResult, SessionCreateParams,
        SessionCreateResult,
    },
};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio_util::compat::{FuturesAsyncReadCompatExt, TokioAsyncReadCompatExt};

struct XorShift64(u64);

impl XorShift64 {
    fn new(seed: u64) -> Self {
        Self(seed)
    }

    fn next_u64(&mut self) -> u64 {
        let mut x = self.0;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        self.0 = x;
        x
    }

    fn gen_range(&mut self, upper: usize) -> usize {
        if upper == 0 {
            return 0;
        }
        (self.next_u64() as usize) % upper
    }

    fn gen_string(&mut self, alphabet: &[u8], max_len: usize) -> String {
        let len = self.gen_range(max_len + 1);
        let mut out = String::with_capacity(len);
        for _ in 0..len {
            let b = alphabet[self.gen_range(alphabet.len())];
            out.push(b as char);
        }
        out
    }
}

// ============================================================================
// 1. 20,000-iteration fuzz of SSH config validators & parsers (D3-10)
// ============================================================================

#[test]
fn fuzz_ssh_config_validators_and_parsers_20000_iters() {
    let mut rng = XorShift64::new(0xD3_10_F0_0D_CAFE_BABE);
    let adversarial_alphabet: &[u8] =
        b"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_:@[]/;$|`'\"\\<>()%*?{}~!#=\t\r\n ";

    // Targeted regression corpus first.
    let must_reject_targets = [
        "",
        "   ",
        "-oProxyCommand=id",
        "user@-oProxyCommand=id",
        "-user@gpu1",
        "ssh://-oEvil",
        "ssh://user@-oProxyCommand=id",
        "ssh://user@host/extra",
        "http://user@host",
        "host;rm -rf /",
        "host\nid",
        "host $(id)",
        "host|cat",
        "host%h",
        "user%r@host",
        "host<in",
        "host>out",
        "host(sub)",
        "host*wild",
        "host?q",
        "host{a,b}",
        "host~tilde",
        "host!bang",
        "host#hash",
        "host:0",
        "host:65536",
        "host:+22",
        "host:abc",
        "host:",
        "@host",
        "user@",
        "a@b@c",
        ".leadingdot",
        "[not-ipv6]",
        "[::1",
        "ssh://[::1]:0",
        "ssh://[::1]:99999",
    ];
    for bad in must_reject_targets {
        assert!(
            validate_ssh_target(bad).is_err(),
            "expected validate_ssh_target({bad:?}) to fail"
        );
    }

    assert_eq!(
        validate_ssh_target("ssh://alice@gpu1.internal:2222").unwrap(),
        "ssh://alice@gpu1.internal:2222"
    );
    assert_eq!(
        validate_ssh_target("alice@gpu1.internal:2222").unwrap(),
        "ssh://alice@gpu1.internal:2222"
    );
    assert_eq!(
        validate_ssh_target("ssh://[2001:db8::1]:2222").unwrap(),
        "ssh://[2001:db8::1]:2222"
    );
    assert_eq!(validate_ssh_target("[2001:db8::1]").unwrap(), "2001:db8::1");
    assert_eq!(
        validate_ssh_target("ssh://[2001:db8::1]").unwrap(),
        "2001:db8::1"
    );
    assert_eq!(
        validate_ssh_target("alice@[2001:db8::1]").unwrap(),
        "alice@2001:db8::1"
    );
    assert_eq!(
        validate_ssh_target("ssh://alice@[2001:db8::1]").unwrap(),
        "alice@2001:db8::1"
    );
    assert_eq!(
        validate_ssh_target("ssh://alice@gpu1.internal").unwrap(),
        "alice@gpu1.internal"
    );
    assert_eq!(
        normalize_request_host("@ssh://alice@gpu1.internal:2222").unwrap(),
        "ssh://alice@gpu1.internal:2222"
    );

    let forbidden_meta: &[u8] = b";|&$`'\"\\<>()%*?{}~!#=";
    let mut accepted_targets = 0usize;

    for iter in 0..20_000 {
        // Construct both pure-random and semi-structured candidate strings.
        let candidate = match iter % 5 {
            0 => rng.gen_string(adversarial_alphabet, 64),
            1 => {
                let u = rng.gen_string(adversarial_alphabet, 12);
                let h = rng.gen_string(adversarial_alphabet, 24);
                format!("{u}@{h}")
            }
            2 => {
                let u = rng.gen_string(b"abc012._-@", 8);
                let h = rng.gen_string(b"abc012.-_[]%", 16);
                let p = rng.gen_range(70_000);
                format!("ssh://{u}@{h}:{p}")
            }
            3 => {
                let seg = rng.next_u64() as u16;
                let port = rng.gen_range(70_000);
                format!("ssh://[2001:db8::{seg:x}]:{port}")
            }
            _ => rng.gen_string(b"abcdefghijklmnopqrstuvwxyz0123456789._-@:[]/", 32),
        };

        if let Ok(norm) = validate_ssh_target(&candidate) {
            accepted_targets += 1;
            assert!(!norm.is_empty() && norm.len() <= 256);
            assert!(
                !norm.starts_with('-'),
                "normalized target starts with '-': {norm:?}"
            );
            assert!(
                !norm
                    .bytes()
                    .any(|b| b < 0x21 || b == 0x7f || forbidden_meta.contains(&b)),
                "normalized target contains forbidden byte: {norm:?}"
            );
            if let Some((_, host_part)) = norm.split_once('@') {
                assert!(
                    !host_part.starts_with('-'),
                    "host part starts with '-': {norm:?}"
                );
            }
            // Portless targets must never retain IPv6 brackets (OpenSSH rejects `[ipv6]` without `ssh://`).
            if !norm.starts_with("ssh://") {
                assert!(
                    !norm.contains('[') && !norm.contains(']'),
                    "portless normalized target retained IPv6 brackets: {norm:?}"
                );
            }
            // Idempotency invariant.
            assert_eq!(
                validate_ssh_target(&norm).unwrap(),
                norm,
                "validate_ssh_target must be idempotent for {norm:?}"
            );
        }

        if let Ok(norm) = normalize_request_host(&format!("@{candidate}")) {
            assert!(!norm.starts_with('-') && !norm.starts_with('@'));
            assert!(
                !norm
                    .bytes()
                    .any(|b| b < 0x21 || b == 0x7f || forbidden_meta.contains(&b))
            );
        }

        if let Ok(alias) = validate_host_alias(&candidate) {
            assert!(!alias.is_empty() && alias.len() <= 64);
            assert!(alias != "local" && alias != "all");
            assert!(!alias.starts_with('-'));
            assert!(
                alias
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
            );
        }

        if let Ok(qhost) = validate_quic_host(&candidate) {
            assert!(!qhost.is_empty() && qhost.len() <= 256);
            assert!(!qhost.contains("://") && !qhost.contains('/'));
            assert!(!qhost.bytes().any(|b| b < 0x21 || b == 0x7f));
        }

        // Fuzz pure parsers every 4th iteration to keep 20,000 iters fast.
        if iter % 4 == 0 {
            let ssh_g = format!(
                "hostname {}\nuser {}\nport {}\nproxyjump {}\nproxycommand {}\n",
                candidate,
                rng.gen_string(adversarial_alphabet, 12),
                rng.gen_range(99_999),
                if iter % 8 == 0 { "none" } else { "bastion" },
                if iter % 12 == 0 {
                    "ssh -W %h:%p"
                } else {
                    "none"
                },
            );
            let parsed = parse_ssh_g_output(
                &ssh_g,
                ResolvedSshTarget {
                    hostname: "fallback".into(),
                    port: None,
                    user: None,
                    has_proxy: false,
                },
            );
            if iter % 8 != 0 || iter % 12 == 0 {
                assert!(parsed.has_proxy);
            }

            let ssh_cfg = format!("Host {candidate} * ?foo !bar -evil github.com valid-host_1\n");
            let aliases = parse_ssh_config_aliases(&ssh_cfg);
            for a in aliases {
                assert!(validate_host_alias(&a).is_ok());
                assert!(!a.starts_with('-'));
                assert!(!a.contains('*') && !a.contains('?') && !a.starts_with('!'));
            }
        }
    }

    assert!(
        accepted_targets > 500,
        "fuzz generator should exercise both valid and invalid targets (accepted={accepted_targets})"
    );
}

// ============================================================================
// 2. 10,000-iteration fuzz of bootstrap candidates, shadow & TTL clamp (D3-4, D3-9, D3-20)
// ============================================================================

#[test]
fn fuzz_bootstrap_candidates_and_shadow_10000_iters() {
    let mut rng = XorShift64::new(0xD3_09_D3_04_D3_20_1234);
    let resolved = ResolvedSshTarget {
        hostname: "203.0.113.9".into(),
        port: Some(22),
        user: Some("ubuntu".into()),
        has_proxy: false,
    };

    for iter in 0..10_000 {
        let count = rng.gen_range(40);
        let mut remote_addrs = Vec::with_capacity(count);
        for _ in 0..count {
            let entry = match rng.gen_range(12) {
                0 => format!(
                    "127.{}.{}.{}",
                    rng.gen_range(256),
                    rng.gen_range(256),
                    rng.gen_range(256)
                ),
                1 => "::1".to_owned(),
                2 => format!(
                    "{}.{}.{}.{}",
                    224 + rng.gen_range(16),
                    rng.gen_range(256),
                    rng.gen_range(256),
                    rng.gen_range(256)
                ),
                3 => format!("ff02::{:x}", 1 + rng.gen_range(255)),
                4 => "255.255.255.255".to_owned(),
                5 => "0.0.0.0".to_owned(),
                6 => "::".to_owned(),
                7 => format!("169.254.{}.{}", rng.gen_range(256), rng.gen_range(256)),
                8 => format!("fe80::{:x}", 1 + rng.gen_range(255)),
                9 => format!(
                    "100.{}.{}.{}",
                    64 + rng.gen_range(64),
                    rng.gen_range(256),
                    1 + rng.gen_range(254)
                ),
                10 => format!("2001:db8::{:x}", 1 + rng.gen_range(65535)),
                _ => "not-an-ip-address".to_owned(),
            };
            remote_addrs.push(entry);
        }

        let ticket = RemoteIssueTicketResult {
            protocol_version: PROTOCOL_VERSION,
            server_version: "0.1.0".into(),
            os: "linux".into(),
            arch: "x86_64".into(),
            linger_enabled: Some(true),
            quic_port: 4433,
            remote_addrs,
            cert_spki_sha256: "a".repeat(64),
            bootstrap_token: "b".repeat(64),
            expires_in_secs: 300,
        };

        let candidates = resolve_udp_candidates(&resolved, None, &ticket);
        assert!(
            candidates.len() <= 1 + MAX_TICKET_REMOTE_ADDRS,
            "ticket.remote_addrs cap exceeded: {}",
            candidates.len()
        );
        for addr in &candidates {
            let ip = addr.ip();
            assert!(!ip.is_loopback(), "loopback leaked from remote_addrs: {ip}");
            assert!(!ip.is_multicast(), "multicast leaked: {ip}");
            assert!(!ip.is_unspecified(), "unspecified leaked: {ip}");
            if let IpAddr::V4(v4) = ip {
                assert!(!v4.is_broadcast(), "broadcast leaked: {v4}");
                assert!(!v4.is_link_local(), "IPv4 link-local leaked: {v4}");
            }
            if let IpAddr::V6(v6) = ip {
                assert!(
                    (v6.segments()[0] & 0xffc0) != 0xfe80,
                    "IPv6 link-local leaked: {v6}"
                );
            }
        }

        // Explicit loopback quic_host override must remain allowed and first.
        if iter % 500 == 0 {
            let with_explicit = resolve_udp_candidates(&resolved, Some("127.0.0.1"), &ticket);
            assert_eq!(
                with_explicit.first().copied(),
                Some(SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 4433))
            );
        }

        // ShadowHostState::block_count() saturation with extreme usize values.
        let mut shadow = ShadowHostState::new(
            "fuzz".into(),
            "fuzz".into(),
            false,
            true,
            vec![],
            None,
            None,
        );
        let s_count = 1 + rng.gen_range(5);
        let mut summaries = Vec::with_capacity(s_count);
        for _ in 0..s_count {
            let block_count = match rng.gen_range(4) {
                0 => usize::MAX,
                1 => usize::MAX / 2,
                2 => usize::MAX - 1,
                _ => rng.gen_range(1000),
            };
            summaries.push(SessionSummary {
                id: SessionId::new_v7(),
                label: None,
                window_count: 1,
                block_count,
                revision: 1,
                attention_state: AgentAttentionState::Idle,
                completion_seq: 0,
            });
        }
        shadow.apply_full_snapshot(summaries, vec![], rng.next_u64());
        let total = shadow.block_count();
        assert!(total > 0 || shadow.summaries.iter().all(|s| s.block_count == 0));
        let _ = shadow.observe_event(&EventFrame {
            seq: rng.next_u64(),
            event: "focus.changed".into(),
            payload: serde_json::json!({}),
        });

        // D3-4: AuthWelcome.expires_in_secs clamping without Instant overflow.
        let raw_ttl = match iter % 6 {
            0 => u64::MAX,
            1 => u64::MAX - 1,
            2 => 0,
            3 => 59,
            4 => 7 * 24 * 3600 + 9999,
            _ => rng.next_u64(),
        };
        let before = Instant::now();
        let exp = compute_resume_expires_at(raw_ttl);
        let delta = exp.saturating_duration_since(before);
        assert!(
            delta >= Duration::from_secs(59) && delta <= Duration::from_secs(7 * 24 * 3600 + 2),
            "clamped TTL out of bounds for raw={raw_ttl}: {delta:?}"
        );
    }
}

// ============================================================================
// 3. 5,000-IP fuzz of QUIC per-IP rate limiter memory safety (D3-5)
// ============================================================================

#[test]
fn fuzz_quic_rate_limiter_5000_iters() {
    let mgr = QuicServerManager::new();
    let mut ips = Vec::with_capacity(5_000);
    for i in 0u32..5_000 {
        if i % 2 == 0 {
            let ip = Ipv4Addr::new(
                198,
                18 + ((i >> 16) as u8),
                ((i >> 8) & 0xff) as u8,
                (i & 0xff) as u8,
            );
            ips.push(IpAddr::V4(ip));
        } else {
            let ip = Ipv6Addr::new(0x2001, 0x0db8, 0, 0, 0, 0, (i >> 16) as u16, i as u16);
            ips.push(IpAddr::V6(ip));
        }
    }

    // Probing 5,000 distinct IPs via `is_rate_limited` must NEVER insert entries!
    for &ip in &ips {
        assert!(!mgr.is_rate_limited(ip));
    }
    assert_eq!(
        mgr.tracked_auth_ip_count(),
        0,
        "is_rate_limited must never allocate map entries for clean IPs"
    );

    // Recording auth failures across 5,000 distinct IPs must stay strictly bounded.
    for &ip in &ips {
        mgr.record_auth_failure(ip);
        assert!(
            mgr.tracked_auth_ip_count() <= MAX_TRACKED_AUTH_IPS,
            "failed_auth_by_ip exceeded cap: {} > {MAX_TRACKED_AUTH_IPS}",
            mgr.tracked_auth_ip_count()
        );
    }
    assert_eq!(mgr.tracked_auth_ip_count(), MAX_TRACKED_AUTH_IPS);

    // A single abusive IP hitting 10 failures must be rate-limited.
    let abuser = IpAddr::V4(Ipv4Addr::new(203, 0, 113, 250));
    for _ in 0..10 {
        mgr.record_auth_failure(abuser);
    }
    assert!(mgr.is_rate_limited(abuser));
    assert!(mgr.tracked_auth_ip_count() <= MAX_TRACKED_AUTH_IPS);

    // revoke_all clears tracked failure state too.
    let _ = mgr.revoke_all();
    assert_eq!(mgr.tracked_auth_ip_count(), 0);
}

// ============================================================================
// 4. Live async splicer cancel-safety chaos test (D3-1)
// ============================================================================

#[tokio::test]
async fn chaos_splicer_cancel_safety_fragmented_frames_under_input_blast() {
    let (local_client, local_hub) = tokio::io::duplex(64 * 1024);
    let (remote_hub, remote_server) = tokio::io::duplex(64 * 1024);

    let splicer_task =
        tokio::spawn(async move { splice_bidirectional_once(local_hub, remote_hub, true).await });

    const NUM_OUT_FRAMES: usize = 400;
    const NUM_IN_FRAMES: usize = 300;

    let (mut remote_r, mut remote_w) = tokio::io::split(remote_server);
    let (mut local_r, mut local_w) = tokio::io::split(local_client);

    // Build deterministic expected output payloads.
    let expected_outputs: Vec<Vec<u8>> = (0..NUM_OUT_FRAMES)
        .map(|i| {
            let len = 32 + ((i * 73) % 4096);
            let mut data = Vec::with_capacity(len);
            let tag = format!("[frame-{i:04}]");
            data.extend_from_slice(tag.as_bytes());
            while data.len() < len {
                data.push(b'A' + ((i + data.len()) % 26) as u8);
            }
            data
        })
        .collect();
    let expected_for_sender = expected_outputs.clone();

    // Remote server streams fragmented multi-chunk PTY & zstd frames.
    let remote_send_task = tokio::spawn(async move {
        let mut rng = XorShift64::new(0xD3_01_C4_05_9999);
        for (idx, payload) in expected_for_sender.iter().enumerate() {
            let (ft, wire_payload) = if idx % 2 == 0 {
                (FRAME_PTY_OUTPUT, payload.clone())
            } else {
                (
                    FRAME_PTY_OUTPUT_ZSTD,
                    compress_frame_payload(payload).expect("zstd compress"),
                )
            };
            let hdr = encode_data_header(ft, wire_payload.len()).expect("encode header");
            let mut full_frame = Vec::with_capacity(hdr.len() + wire_payload.len());
            full_frame.extend_from_slice(&hdr);
            full_frame.extend_from_slice(&wire_payload);

            // Deliberately fragment header + payload across tiny chunks with yields
            // to trigger mid-frame tokio::select! preemption on every single frame!
            let mut offset = 0usize;
            while offset < full_frame.len() {
                let step = if offset < 5 {
                    1 + rng.gen_range(2)
                } else {
                    7 + rng.gen_range(127)
                };
                let end = (offset + step).min(full_frame.len());
                remote_w.write_all(&full_frame[offset..end]).await.unwrap();
                remote_w.flush().await.unwrap();
                offset = end;
                tokio::task::yield_now().await;
            }
        }
    });

    // Remote server verifies every blasted FRAME_INPUT arrives intact.
    let remote_recv_task = tokio::spawn(async move {
        let mut received = Vec::with_capacity(NUM_IN_FRAMES);
        while received.len() < NUM_IN_FRAMES {
            let mut hdr = [0u8; 5];
            remote_r.read_exact(&mut hdr).await.unwrap();
            let total_len = u32::from_be_bytes([hdr[0], hdr[1], hdr[2], hdr[3]]) as usize;
            let ft = hdr[4];
            assert_eq!(ft, FRAME_INPUT);
            let mut payload = vec![0u8; total_len - 1];
            remote_r.read_exact(&mut payload).await.unwrap();
            received.push(payload);
        }
        received
    });

    // Local client blasts FRAME_INPUT keystrokes every ~100us concurrently!
    let local_send_task = tokio::spawn(async move {
        for i in 0..NUM_IN_FRAMES {
            let msg = format!("key-{i:04}\n");
            let hdr = encode_data_header(FRAME_INPUT, msg.len()).unwrap();
            local_w.write_all(&hdr).await.unwrap();
            local_w.write_all(msg.as_bytes()).await.unwrap();
            local_w.flush().await.unwrap();
            if i % 3 == 0 {
                tokio::time::sleep(Duration::from_micros(100)).await;
            } else {
                tokio::task::yield_now().await;
            }
        }
    });

    // Local client reads and verifies all 400 output frames byte-for-byte!
    let local_recv_task = tokio::spawn(async move {
        let mut got = Vec::with_capacity(NUM_OUT_FRAMES);
        while got.len() < NUM_OUT_FRAMES {
            let mut hdr = [0u8; 5];
            local_r.read_exact(&mut hdr).await.unwrap();
            let total_len = u32::from_be_bytes([hdr[0], hdr[1], hdr[2], hdr[3]]) as usize;
            let ft = hdr[4];
            let mut wire_payload = vec![0u8; total_len - 1];
            local_r.read_exact(&mut wire_payload).await.unwrap();
            let decoded = match ft {
                FRAME_PTY_OUTPUT => wire_payload,
                FRAME_PTY_OUTPUT_ZSTD => {
                    decompress_frame_payload(&wire_payload, MAX_DATA_FRAME_BYTES).unwrap()
                }
                other => panic!("unexpected frame type 0x{other:02x} (frame desync!)"),
            };
            got.push(decoded);
        }
        got
    });

    tokio::time::timeout(Duration::from_secs(15), async {
        remote_send_task.await.unwrap();
        local_send_task.await.unwrap();
        let got_outputs = local_recv_task.await.unwrap();
        let got_inputs = remote_recv_task.await.unwrap();

        assert_eq!(got_outputs.len(), expected_outputs.len());
        for (i, (got, exp)) in got_outputs.iter().zip(expected_outputs.iter()).enumerate() {
            assert_eq!(got, exp, "output frame {i} corrupted or desynced");
        }
        assert_eq!(got_inputs.len(), NUM_IN_FRAMES);
        for (i, inp) in got_inputs.iter().enumerate() {
            assert_eq!(inp, format!("key-{i:04}\n").as_bytes());
        }
    })
    .await
    .expect("cancel-safety chaos test timed out");

    splicer_task.abort();
}

// ============================================================================
// 5. Regression tests for D3-2, D3-7, D3-16, D3-19
// ============================================================================

struct IsolatedDaemon {
    root: PathBuf,
    owner_sock: PathBuf,
    state: Arc<ServerState>,
    handle: tokio::task::JoinHandle<()>,
}

impl IsolatedDaemon {
    async fn start(tag: &str) -> Self {
        static COUNTER: AtomicU64 = AtomicU64::new(1);
        let seq = COUNTER.fetch_add(1, Ordering::Relaxed);
        let root = PathBuf::from(format!("/tmp/arf-{}-{seq}-{tag}", std::process::id()));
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
            block_sock.clone(),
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

#[tokio::test]
async fn regression_d3_2_reconnect_task_does_not_self_abort_and_starts_shadow_event_loop() {
    let hub_daemon = IsolatedDaemon::start("hub-d3-2").await;
    let remote = IsolatedDaemon::start("rem-d3-2").await;

    let ticket = remote
        .state
        .quic_server
        .issue_ticket(Arc::clone(&remote.state), None, Some(120))
        .expect("issue_ticket");
    let addr = SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), ticket.quic_port);
    let (quic, cred) = QuicTransport::connect_bootstrap(
        addr,
        &ticket.cert_spki_sha256,
        &ticket.bootstrap_token,
        hub_daemon.state.remote_hub.client_signing_key(),
        Duration::from_secs(3),
    )
    .await
    .expect("QUIC bootstrap");

    hub_daemon
        .state
        .remote_hub
        .attach_direct_transport("rc-box", RemoteTransport::Quic(quic), Some(cred))
        .await
        .expect("attach");

    // Trigger background reconnect: `reconnect_task` sleeps 250ms then invokes
    // `connect_host("rc-box")` -> Tier-2 Zero-SSH QUIC Resume -> `install_connected_transport`.
    // Before D3-2, `install_connected_transport` self-aborted `reconnect_task`,
    // preventing `refresh_shadow_snapshot` and `run_shadow_event_loop` from ever starting!
    hub_daemon
        .state
        .remote_hub
        .trigger_reconnect("rc-box", None)
        .await;

    // Wait for `reconnect_task` to finish reconnecting via Tier-2 QUIC Resume.
    let mut reconnected = false;
    for _ in 0..80 {
        let list = hub_daemon.state.remote_hub.host_list().await;
        if let Some(h) = list.hosts.iter().find(|h| h.name == "rc-box")
            && h.state == HostConnectionState::Connected
            && h.reconnect_count >= 1
        {
            reconnected = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    assert!(
        reconnected,
        "reconnect_task failed to reconnect via Tier-2 QUIC resume"
    );

    // Create a session DIRECTLY on remote daemon (bypassing local hub RPCs) and verify
    // the hub's Shadow Cache receives it via the live `run_shadow_event_loop`!
    let rem_sock = remote.owner_sock.clone();
    tokio::task::spawn_blocking(move || {
        let mut c = ControlClient::connect(&rem_sock, None).unwrap();
        let _: SessionCreateResult = c
            .call(
                "session.create",
                &SessionCreateParams {
                    label: Some("post-reconnect-shadow-ok".into()),
                    argv: Some(vec!["/bin/sh".into()]),
                    no_sandbox: true,
                    ..Default::default()
                },
            )
            .unwrap();
    })
    .await
    .unwrap();

    let mut saw_shadow_update = false;
    for _ in 0..80 {
        let res = hub_daemon
            .state
            .remote_hub
            .host_sessions(
                &HostSessionsParams {
                    host: Some("rc-box".into()),
                    tag: None,
                    include_local: false,
                },
                None,
            )
            .await;
        if res.entries.first().is_some_and(|e| {
            e.sessions
                .iter()
                .any(|s| s.label.as_deref() == Some("post-reconnect-shadow-ok"))
        }) {
            saw_shadow_update = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    assert!(
        saw_shadow_update,
        "Shadow Cache event loop did not start after reconnect_task completed (D3-2 regression)"
    );

    remote.stop().await;
    hub_daemon.stop().await;
}

#[tokio::test]
async fn regression_d3_7_yamux_too_many_streams_keeps_connection_alive() {
    let (client_io, server_io) = tokio::io::duplex(256 * 1024);

    // Minimal yamux server that echoes on every accepted stream until EOF.
    let server_task = tokio::spawn(async move {
        let mut cfg = yamux::Config::default();
        cfg.set_max_num_streams(144);
        let mut conn = yamux::Connection::new(server_io.compat(), cfg, yamux::Mode::Server);
        loop {
            match poll_fn(|cx| conn.poll_next_inbound(cx)).await {
                Some(Ok(stream)) => {
                    tokio::spawn(async move {
                        let mut s = stream.compat();
                        let mut buf = [0u8; 64];
                        while let Ok(n) = s.read(&mut buf).await {
                            if n == 0 {
                                break;
                            }
                            if s.write_all(&buf[..n]).await.is_err() {
                                break;
                            }
                            let _ = s.flush().await;
                        }
                    });
                }
                Some(Err(_)) | None => break,
            }
        }
    });

    let mux = SshMuxTransport::from_io(client_io, None, false);

    // Open all 128 allowed streams.
    let mut held_streams = Vec::with_capacity(128);
    for i in 0..128 {
        let s = mux
            .open_stream()
            .await
            .unwrap_or_else(|e| panic!("failed opening stream {i}: {e}"));
        held_streams.push(s);
    }

    // 129th stream must fail with TooManyStreams WITHOUT killing the yamux driver!
    let err = mux
        .open_stream()
        .await
        .expect_err("129th stream must fail with TooManyStreams");
    assert_eq!(err.kind(), std::io::ErrorKind::WouldBlock);
    assert!(
        !mux.is_closed(),
        "TooManyStreams must NOT terminate the yamux connection (D3-7 regression)"
    );

    // Verify an existing open stream still works seamlessly!
    held_streams[0].write_all(b"ALIVE_OK").await.unwrap();
    held_streams[0].flush().await.unwrap();
    let mut reply = [0u8; 8];
    held_streams[0].read_exact(&mut reply).await.unwrap();
    assert_eq!(&reply, b"ALIVE_OK");

    // Drop one stream and confirm a new stream can now be opened once the slot closes.
    let mut to_close = held_streams.pop().unwrap();
    let _ = to_close.shutdown().await;
    drop(to_close);
    let mut reopened = false;
    for _ in 0..40 {
        if let Ok(mut s) = mux.open_stream().await {
            s.write_all(b"REOPENED").await.unwrap();
            s.flush().await.unwrap();
            let mut r = [0u8; 8];
            s.read_exact(&mut r).await.unwrap();
            assert_eq!(&r, b"REOPENED");
            reopened = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(15)).await;
    }
    assert!(
        reopened,
        "should be able to open a new stream after closing one"
    );

    drop(held_streams);
    mux.close().await;
    server_task.abort();
}

#[tokio::test]
async fn regression_d3_16_active_stream_prevents_ad_hoc_idle_reaping() {
    let tmp = PathBuf::from(format!("/tmp/arf-d3-16-{}", std::process::id()));
    let _ = fs::remove_dir_all(&tmp);
    fs::create_dir_all(&tmp).unwrap();
    let hub = RemoteHub::new_with_config_path(tmp.clone(), tmp.join("hosts.toml"));

    let (client_io, server_io) = tokio::io::duplex(64 * 1024);
    let server_task = tokio::spawn(async move {
        let mut cfg = yamux::Config::default();
        cfg.set_max_num_streams(128);
        let mut conn = yamux::Connection::new(server_io.compat(), cfg, yamux::Mode::Server);
        while let Some(Ok(_stream)) = poll_fn(|cx| conn.poll_next_inbound(cx)).await {}
    });

    let mux = SshMuxTransport::from_io(client_io, None, false);
    hub.attach_direct_transport_with_mode(
        "adhoc-box",
        RemoteTransport::SshMux(Arc::clone(&mux)),
        None,
        true,
    )
    .await
    .expect("attach ad-hoc host");

    let active_guard = hub
        .acquire_active_stream_guard("adhoc-box")
        .await
        .expect("active stream guard");

    // Reap with 0s idle threshold while an active stream guard is held -> MUST NOT reap!
    hub.reap_idle_ad_hoc_with_threshold(Duration::ZERO).await;
    assert!(
        !mux.is_closed(),
        "ad-hoc host with active stream must not be reaped (D3-16 regression)"
    );
    let list = hub.host_list().await;
    let status = list.hosts.iter().find(|h| h.name == "adhoc-box").unwrap();
    assert_eq!(status.state, HostConnectionState::Connected);

    // Release active stream guard -> reap with 0s idle threshold MUST now reap cleanly!
    drop(active_guard);
    hub.reap_idle_ad_hoc_with_threshold(Duration::ZERO).await;
    assert!(
        mux.is_closed(),
        "idle ad-hoc host with 0 active streams should be reaped"
    );
    let list_after = hub.host_list().await;
    let status_after = list_after
        .hosts
        .iter()
        .find(|h| h.name == "adhoc-box")
        .unwrap();
    assert_eq!(status_after.state, HostConnectionState::Disconnected);

    hub.shutdown().await;
    server_task.abort();
    let _ = fs::remove_dir_all(&tmp);
}

#[tokio::test]
async fn regression_d3_19_non_idempotent_rpc_not_double_executed() {
    assert!(is_idempotent_rpc_method("session.list"));
    assert!(is_idempotent_rpc_method("server.version"));
    assert!(is_idempotent_rpc_method("block.capture"));
    assert!(!is_idempotent_rpc_method("session.create"));
    assert!(!is_idempotent_rpc_method("block.input"));
    assert!(!is_idempotent_rpc_method("block.close"));
    assert!(!is_idempotent_rpc_method("server.stop"));

    let tmp = PathBuf::from(format!("/tmp/arf-d3-19-{}", std::process::id()));
    let _ = fs::remove_dir_all(&tmp);
    fs::create_dir_all(&tmp).unwrap();
    let hub = RemoteHub::new_with_config_path(tmp.clone(), tmp.join("hosts.toml"));

    let create_count = Arc::new(AtomicUsize::new(0));
    let create_count_srv = Arc::clone(&create_count);

    let (client_io, server_io) = tokio::io::duplex(64 * 1024);
    let server_task = tokio::spawn(async move {
        let mut cfg = yamux::Config::default();
        cfg.set_max_num_streams(144);
        let mut conn = yamux::Connection::new(server_io.compat(), cfg, yamux::Mode::Server);
        loop {
            match poll_fn(|cx| conn.poll_next_inbound(cx)).await {
                Some(Ok(stream)) => {
                    let count = Arc::clone(&create_count_srv);
                    tokio::spawn(async move {
                        let mut s = stream.compat();
                        loop {
                            let mut len_buf = [0u8; 4];
                            if s.read_exact(&mut len_buf).await.is_err() {
                                return;
                            }
                            let len = u32::from_be_bytes(len_buf) as usize;
                            let mut body = vec![0u8; len];
                            if s.read_exact(&mut body).await.is_err() {
                                return;
                            }
                            let Ok(req) = serde_json::from_slice::<Request>(&body) else {
                                return;
                            };
                            let reply_json = match req.method.as_str() {
                                "session.create" => {
                                    count.fetch_add(1, Ordering::SeqCst);
                                    // Simulate link drop AFTER server executed the mutation
                                    // but BEFORE the response reached the client!
                                    let _ = s.shutdown().await;
                                    return;
                                }
                                "server.version" => serde_json::json!({
                                    "id": req.id,
                                    "result": {
                                        "version": "0.1.0-mock",
                                        "protocol_version": PROTOCOL_VERSION,
                                        "pid": 1
                                    }
                                }),
                                "session.list" => serde_json::json!({
                                    "id": req.id,
                                    "result": { "sessions": [] }
                                }),
                                "session.attach" => serde_json::json!({
                                    "id": req.id,
                                    "result": { "current_seq": 0 }
                                }),
                                _ => serde_json::json!({
                                    "id": req.id,
                                    "result": {}
                                }),
                            };
                            let bytes = serde_json::to_vec(&reply_json).unwrap();
                            let hdr = (bytes.len() as u32).to_be_bytes();
                            if s.write_all(&hdr).await.is_err()
                                || s.write_all(&bytes).await.is_err()
                                || s.flush().await.is_err()
                            {
                                return;
                            }
                            if req.method == "session.attach" {
                                // Keep the shadow event subscription open until transport closes.
                                let mut sink = [0u8; 16];
                                let _ = s.read(&mut sink).await;
                                return;
                            }
                        }
                    });
                }
                Some(Err(_)) | None => break,
            }
        }
    });

    let mux = SshMuxTransport::from_io(client_io, None, false);
    hub.attach_direct_transport("rpc-box", RemoteTransport::SshMux(mux), None)
        .await
        .expect("attach");

    let req = Request {
        id: 42,
        method: "session.create".to_owned(),
        params: serde_json::json!({}),
        token: None,
        host: Some("rpc-box".to_owned()),
    };
    let resp = hub.forward_rpc("rpc-box", req).await;
    assert!(
        resp.error.is_some(),
        "expected error response when stream drops after write"
    );
    assert_eq!(
        create_count.load(Ordering::SeqCst),
        1,
        "non-idempotent session.create must NEVER be executed more than once (D3-19 regression)"
    );

    hub.shutdown().await;
    server_task.abort();
    let _ = fs::remove_dir_all(&tmp);
}
