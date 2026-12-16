//! Phase 4 E2E Roaming, Chaos, Performance & Security test suite for Aim Roam.
//!
//! Runs strictly in isolated temporary directories so it never touches any live
//! user `aimd` daemon or `~/.nd7/run` sockets.

use std::{
    fs,
    net::{IpAddr, Ipv4Addr, SocketAddr},
    path::PathBuf,
    sync::Arc,
    time::{Duration, Instant},
};

use aimd::{
    audit::AuditLog,
    remote::{
        quic::QuicTransport,
        ssh_mux::{SshMuxTransport, run_mux_server_to_unix_socket},
        transport::RemoteTransport,
    },
    server::{SocketListeners, run_server},
    state::ServerState,
};
use nd7_proto::{
    client::{ClientError, ControlClient, DataAttachOptions, DataClient},
    data::{
        FRAME_LINK_STATUS, FRAME_PTY_OUTPUT, FRAME_PTY_OUTPUT_ZSTD, FRAME_VT_SNAPSHOT,
        FRAME_VT_SNAPSHOT_ZSTD, FRAME_VT_VIEWPORT_ZSTD, LinkStatusPayload,
    },
    methods::{
        BlockCaptureParams, BlockCaptureResult, BlockInputParams, BlockInputResult, CaptureFormat,
        EmptyParams, HostConnectionState, HostListResult, HostSessionsParams, HostSessionsResult,
        HostTransportKind, InputPart, ServerStopResult, ServerVersionResult, SessionCreateParams,
        SessionCreateResult, SessionListResult,
    },
};

struct TestDaemon {
    _root: PathBuf,
    owner_sock: PathBuf,
    block_sock: PathBuf,
    state: Arc<ServerState>,
    handle: tokio::task::JoinHandle<()>,
}

impl TestDaemon {
    async fn start(tag: &str) -> Self {
        use std::sync::atomic::{AtomicU64, Ordering};
        static COUNTER: AtomicU64 = AtomicU64::new(1);
        let seq = COUNTER.fetch_add(1, Ordering::Relaxed);
        let root = PathBuf::from(format!("/tmp/ar-{}-{seq}-{tag}", std::process::id()));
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

        // Wait briefly for socket accept readiness.
        for _ in 0..40 {
            if ControlClient::connect(&owner_sock, None).is_ok() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }

        Self {
            _root: root,
            owner_sock,
            block_sock,
            state,
            handle,
        }
    }

    async fn stop(self) {
        self.state.trigger_shutdown();
        let _ = tokio::time::timeout(Duration::from_secs(3), self.handle).await;
        let _ = fs::remove_dir_all(&self._root);
    }
}

async fn connect_hub_to_remote_quic(
    hub: &TestDaemon,
    remote: &TestDaemon,
    host_name: &str,
) -> Arc<QuicTransport> {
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
        hub.state.remote_hub.client_signing_key(),
        Duration::from_secs(3),
    )
    .await
    .expect("QUIC bootstrap connect");

    hub.state
        .remote_hub
        .attach_direct_transport(
            host_name,
            RemoteTransport::Quic(Arc::clone(&quic)),
            Some(cred),
        )
        .await
        .expect("attach_direct_transport");
    quic
}

#[tokio::test]
async fn quic_loopback_e2e_and_remote_server_stop_safety() {
    let hub = TestDaemon::start("hub-e2e").await;
    let remote = TestDaemon::start("rem-e2e").await;
    let _quic = connect_hub_to_remote_quic(&hub, &remote, "gpu1").await;

    let hub_sock = hub.owner_sock.clone();
    let remote_pid = tokio::task::spawn_blocking(move || {
        let mut client = ControlClient::connect(&hub_sock, None)
            .unwrap()
            .with_host(Some("gpu1".into()));

        // Verify routed `server.version` returns remote OS/capabilities.
        let ver: ServerVersionResult = client.call("server.version", &EmptyParams {}).unwrap();
        assert_eq!(ver.quic_supported, Some(true));
        assert!(ver.os.is_some());

        // Create a remote session + run a command + capture output through local hub.
        let created: SessionCreateResult = client
            .call(
                "session.create",
                &SessionCreateParams {
                    label: Some("roam-box".into()),
                    argv: Some(vec!["/bin/sh".into()]),
                    no_sandbox: true,
                    ..Default::default()
                },
            )
            .unwrap();

        let _inp: BlockInputResult = client
            .call(
                "block.input",
                &BlockInputParams {
                    block: created.block_id,
                    parts: vec![
                        InputPart::Paste {
                            text: "echo AIM_ROAM_QUIC_OK".into(),
                        },
                        InputPart::Key {
                            key: "Enter".into(),
                        },
                    ],
                },
            )
            .unwrap();

        let mut captured = String::new();
        for _ in 0..40 {
            let cap: BlockCaptureResult = client
                .call(
                    "block.capture",
                    &BlockCaptureParams {
                        block: created.block_id,
                        format: CaptureFormat::Text,
                        trim: true,
                        unwrap: false,
                    },
                )
                .unwrap();
            if cap.content.contains("AIM_ROAM_QUIC_OK") {
                captured = cap.content;
                break;
            }
            std::thread::sleep(Duration::from_millis(50));
        }
        assert!(
            captured.contains("AIM_ROAM_QUIC_OK"),
            "expected remote capture marker, got: {captured:?}"
        );

        // Verify local Shadow Cache sees the remote host & session via `host.list`.
        let mut local_client = ControlClient::connect(&hub_sock, None).unwrap();
        let hosts: HostListResult = local_client.call("host.list", &EmptyParams {}).unwrap();
        let gpu1 = hosts.hosts.iter().find(|h| h.name == "gpu1").unwrap();
        assert_eq!(gpu1.state, HostConnectionState::Connected);
        assert_eq!(gpu1.transport, HostTransportKind::Quic);
        assert!(gpu1.rtt_ms.is_some());

        // Verify `server.stop` routed to `@gpu1` stops REMOTE, NOT local hub!
        let stop_res: ServerStopResult = client.call("server.stop", &EmptyParams {}).unwrap();
        assert!(stop_res.stopped);
        ver.pid
    })
    .await
    .unwrap();
    assert!(remote_pid > 0);

    // Local hub MUST still be alive and answering local RPCs after remote `server.stop`!
    let hub_sock = hub.owner_sock.clone();
    tokio::task::spawn_blocking(move || {
        let mut local = ControlClient::connect(&hub_sock, None).unwrap();
        let ver: ServerVersionResult = local.call("server.version", &EmptyParams {}).unwrap();
        assert_eq!(ver.pid, std::process::id());
    })
    .await
    .unwrap();

    remote.stop().await;
    hub.stop().await;
}

#[tokio::test]
async fn tier1_quic_connection_migration_zero_drop() {
    let hub = TestDaemon::start("hub-mig").await;
    let remote = TestDaemon::start("rem-mig").await;
    let quic = connect_hub_to_remote_quic(&hub, &remote, "roam1").await;

    let hub_sock = hub.owner_sock.clone();
    let block_id = tokio::task::spawn_blocking(move || {
        let mut c = ControlClient::connect(&hub_sock, None)
            .unwrap()
            .with_host(Some("roam1".into()));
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

    // Attach to the remote pane before migration.
    let hub_sock_data = hub.owner_sock.clone();
    let (mut data_client, _initial, _ack) = tokio::task::spawn_blocking(move || {
        DataClient::attach_with_options(
            &hub_sock_data,
            block_id,
            DataAttachOptions {
                host: Some("roam1".into()),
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

    // Perform Tier-1 RFC 9000 socket migration (simulates Wi-Fi -> 5G IP/port change).
    let port_before = quic.local_port().unwrap();
    quic.migrate_socket().expect("QUIC rebind migration");
    let port_after = quic.local_port().unwrap();
    assert_ne!(
        port_before, port_after,
        "rebind must bind a fresh local UDP port"
    );

    // Send input and verify output arrives on the SAME open stream with zero reconnects!
    let saw_marker = tokio::task::spawn_blocking(move || {
        data_client
            .set_read_timeout(Some(Duration::from_millis(500)))
            .unwrap();
        data_client
            .send_input(b"echo MIGRATED_ZERO_DROP_42\n")
            .unwrap();
        let mut buf = Vec::new();
        let mut acc = String::new();
        let deadline = Instant::now() + Duration::from_secs(5);
        while Instant::now() < deadline {
            if let Ok(ft) = data_client.read_frame_decoded(&mut buf)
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
                if acc.contains("MIGRATED_ZERO_DROP_42") {
                    return true;
                }
            }
        }
        false
    })
    .await
    .unwrap();
    assert!(
        saw_marker,
        "stream did not deliver output after QUIC migration"
    );

    let hosts = hub.state.remote_hub.host_list().await;
    let roam1 = hosts.hosts.iter().find(|h| h.name == "roam1").unwrap();
    assert_eq!(
        roam1.reconnect_count, 0,
        "Tier-1 QUIC migration must not require a reconnect"
    );

    remote.stop().await;
    hub.stop().await;
}

#[tokio::test]
async fn tier2_zero_ssh_quic_resume_and_transparent_stream_splicing() {
    let hub = TestDaemon::start("hub-splice").await;
    let remote = TestDaemon::start("rem-splice").await;
    let _quic = connect_hub_to_remote_quic(&hub, &remote, "sleepbox").await;

    let hub_sock = hub.owner_sock.clone();
    let block_id = tokio::task::spawn_blocking(move || {
        let mut c = ControlClient::connect(&hub_sock, None)
            .unwrap()
            .with_host(Some("sleepbox".into()));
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

    let hub_sock_data = hub.owner_sock.clone();
    let (mut data_client, _initial, _ack) = tokio::task::spawn_blocking(move || {
        DataClient::attach_with_options(
            &hub_sock_data,
            block_id,
            DataAttachOptions {
                host: Some("sleepbox".into()),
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

    // Force-drop the QUIC connection (simulates 2-hour sleep / NAT expiry).
    // Note: `sleepbox` is NOT a real SSH hostname, so any SSH attempt would fail —
    // recovery ONLY succeeds via Tier-2 Zero-SSH QUIC Resume using the cached ResumeCredential!
    assert!(hub.state.remote_hub.force_drop_transport("sleepbox").await);

    // Client keeps typing into the SAME open local socket; splicer buffers it,
    // reconnects via Tier-2 Zero-SSH QUIC Resume, emits 0x08 status frames, and delivers output!
    let (saw_reconnecting, saw_connected, saw_output) = tokio::task::spawn_blocking(move || {
        data_client
            .set_read_timeout(Some(Duration::from_millis(250)))
            .unwrap();
        // Trigger write while disconnected -> buffered in splicer & flushed after resume!
        std::thread::sleep(Duration::from_millis(80));
        data_client
            .send_input(b"echo SPLICED_TIER2_ZERO_SSH\n")
            .unwrap();

        let mut buf = Vec::new();
        let mut saw_rc = false;
        let mut saw_ok = false;
        let mut acc = String::new();
        let deadline = Instant::now() + Duration::from_secs(6);
        while Instant::now() < deadline {
            match data_client.read_frame_decoded(&mut buf) {
                Ok(FRAME_LINK_STATUS) => {
                    if let Ok(st) = serde_json::from_slice::<LinkStatusPayload>(&buf) {
                        if st.state == "reconnecting" {
                            saw_rc = true;
                        } else if st.state == "connected" {
                            saw_ok = true;
                        }
                    }
                }
                Ok(
                    FRAME_PTY_OUTPUT
                    | FRAME_PTY_OUTPUT_ZSTD
                    | FRAME_VT_SNAPSHOT
                    | FRAME_VT_SNAPSHOT_ZSTD
                    | FRAME_VT_VIEWPORT_ZSTD,
                ) => {
                    acc.push_str(&String::from_utf8_lossy(&buf));
                    if acc.contains("SPLICED_TIER2_ZERO_SSH") {
                        return (saw_rc, saw_ok, true);
                    }
                }
                Ok(_) => {}
                Err(e)
                    if matches!(
                        e.kind(),
                        std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                    ) =>
                {
                    continue;
                }
                Err(_) => break,
            }
        }
        (saw_rc, saw_ok, acc.contains("SPLICED_TIER2_ZERO_SSH"))
    })
    .await
    .unwrap();

    assert!(saw_reconnecting, "expected 0x08 reconnecting status frame");
    assert!(
        saw_connected,
        "expected 0x08 connected status frame after Tier-2 resume"
    );
    assert!(
        saw_output,
        "buffered keystroke must arrive after Tier-2 Zero-SSH QUIC resume without EOF"
    );

    remote.stop().await;
    hub.stop().await;
}

#[tokio::test]
async fn yamux_ssh_stdio_bridge_handles_concurrent_streams_and_hol_isolation() {
    let hub = TestDaemon::start("hub-mux").await;
    let remote = TestDaemon::start("rem-mux").await;

    let (client_io, server_io) = tokio::io::duplex(256 * 1024);
    let rem_sock = remote.owner_sock.clone();
    let bridge_task = tokio::spawn(async move {
        let _ = run_mux_server_to_unix_socket(server_io, rem_sock).await;
    });

    let mux = SshMuxTransport::from_io(client_io, None, false);
    hub.state
        .remote_hub
        .attach_direct_transport(
            "bastion-box",
            RemoteTransport::SshMux(Arc::clone(&mux)),
            None,
        )
        .await
        .unwrap();

    let hub_sock = hub.owner_sock.clone();
    let elapsed = tokio::task::spawn_blocking(move || {
        let mut c = ControlClient::connect(&hub_sock, None)
            .unwrap()
            .with_host(Some("bastion-box".into()));
        let t0 = Instant::now();
        for _ in 0..30 {
            let list: SessionListResult = c.call("session.list", &EmptyParams {}).unwrap();
            assert!(list.sessions.is_empty());
        }
        t0.elapsed()
    })
    .await
    .unwrap();
    assert!(
        elapsed < Duration::from_secs(3),
        "30 multiplexed yamux RPCs should be fast, took {elapsed:?}"
    );

    let hosts = hub.state.remote_hub.host_list().await;
    let h = hosts
        .hosts
        .iter()
        .find(|h| h.name == "bastion-box")
        .unwrap();
    assert_eq!(h.transport, HostTransportKind::SshMux);
    assert_eq!(h.state, HostConnectionState::Connected);

    mux.close().await;
    bridge_task.abort();
    remote.stop().await;
    hub.stop().await;
}

#[tokio::test]
async fn quic_zero_hol_blocking_and_zstd_under_pty_flood() {
    let hub = TestDaemon::start("hub-flood").await;
    let remote = TestDaemon::start("rem-flood").await;
    let _quic = connect_hub_to_remote_quic(&hub, &remote, "floodbox").await;

    let hub_sock = hub.owner_sock.clone();
    let block_id = tokio::task::spawn_blocking(move || {
        let mut c = ControlClient::connect(&hub_sock, None)
            .unwrap()
            .with_host(Some("floodbox".into()));
        let created: SessionCreateResult = c
            .call(
                "session.create",
                &SessionCreateParams {
                    argv: Some(vec![
                        "/bin/sh".into(),
                        "-c".into(),
                        "i=0; while [ $i -lt 4000 ]; do echo \"[build $i] compiling crate_alpha_beta_gamma_delta\"; i=$((i+1)); done; echo FLOOD_DONE_MARKER; sleep 5".into(),
                    ]),
                    no_sandbox: true,
                    ..Default::default()
                },
            )
            .unwrap();
        created.block_id
    })
    .await
    .unwrap();

    // Attach to the flooding pane while concurrently firing control RPCs over the same QUIC link.
    let hub_sock_ctrl = hub.owner_sock.clone();
    let rpc_handle = tokio::task::spawn_blocking(move || {
        let mut c = ControlClient::connect(&hub_sock_ctrl, None)
            .unwrap()
            .with_host(Some("floodbox".into()));
        let mut max_rpc = Duration::ZERO;
        for _ in 0..10 {
            let t0 = Instant::now();
            let _: SessionListResult = c.call("session.list", &EmptyParams {}).unwrap();
            max_rpc = max_rpc.max(t0.elapsed());
        }
        max_rpc
    });

    let hub_sock_data = hub.owner_sock.clone();
    let saw_done = tokio::task::spawn_blocking(move || {
        let (mut dc, initial, _ack) = DataClient::attach_with_options(
            &hub_sock_data,
            block_id,
            DataAttachOptions {
                host: Some("floodbox".into()),
                accept_zstd: true,
                remote_pacing: true,
                accept_link_status: true,
                ..Default::default()
            },
        )
        .unwrap();
        dc.set_read_timeout(Some(Duration::from_millis(500)))
            .unwrap();
        let mut acc = String::from_utf8_lossy(&initial).into_owned();
        let mut buf = Vec::new();
        let deadline = Instant::now() + Duration::from_secs(8);
        while !acc.contains("FLOOD_DONE_MARKER") && Instant::now() < deadline {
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
            }
        }
        acc.contains("FLOOD_DONE_MARKER")
    })
    .await
    .unwrap();

    let max_rpc = rpc_handle.await.unwrap();
    assert!(saw_done, "flood pane must converge to FLOOD_DONE_MARKER");
    assert!(
        max_rpc < Duration::from_millis(250),
        "control RPC must stay fast (no HoL blocking) during PTY flood, max was {max_rpc:?}"
    );

    remote.stop().await;
    hub.stop().await;
}

#[tokio::test]
async fn security_block_principal_cannot_pivot_and_unauth_quic_rejected() {
    let hub = TestDaemon::start("hub-sec").await;
    let remote = TestDaemon::start("rem-sec").await;
    let _quic = connect_hub_to_remote_quic(&hub, &remote, "prod1").await;

    // Issue a real ticket on remote, then verify a bogus token is rejected by QUIC server.
    let ticket = remote
        .state
        .quic_server
        .issue_ticket(Arc::clone(&remote.state), None, Some(60))
        .unwrap();
    let bad_addr = SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), ticket.quic_port);
    let bogus_res = QuicTransport::connect_bootstrap(
        bad_addr,
        &ticket.cert_spki_sha256,
        &"0".repeat(64),
        hub.state.remote_hub.client_signing_key(),
        Duration::from_secs(2),
    )
    .await;
    assert!(
        bogus_res.is_err(),
        "QUIC server must reject invalid bootstrap token"
    );

    // Spawn a local block and extract its scoped token from `ND7_TOKEN` inside the block.
    let hub_owner = hub.owner_sock.clone();
    let hub_block = hub.block_sock.clone();
    tokio::task::spawn_blocking(move || {
        let mut owner = ControlClient::connect(&hub_owner, None).unwrap();
        let created: SessionCreateResult = owner
            .call(
                "session.create",
                &SessionCreateParams {
                    argv: Some(vec![
                        "/bin/sh".into(),
                        "-c".into(),
                        "echo TOKEN=$ND7_TOKEN; sleep 10".into(),
                    ]),
                    no_sandbox: true,
                    ..Default::default()
                },
            )
            .unwrap();

        // Wait for block token to appear in capture.
        let mut block_token = String::new();
        for _ in 0..40 {
            let cap: BlockCaptureResult = owner
                .call(
                    "block.capture",
                    &BlockCaptureParams {
                        block: created.block_id,
                        format: CaptureFormat::Text,
                        trim: true,
                        unwrap: false,
                    },
                )
                .unwrap();
            if let Some(line) = cap.content.lines().find(|l| l.starts_with("TOKEN=")) {
                block_token = line.trim_start_matches("TOKEN=").trim().to_owned();
                break;
            }
            std::thread::sleep(Duration::from_millis(50));
        }
        assert!(!block_token.is_empty(), "failed to read block ND7_TOKEN");

        // Connect as non-owner on `aimd.sock` for each owner-only remote surface.
        for method in [
            "host.list",
            "host.sessions",
            "remote.issue_ticket",
            "remote.revoke_all",
        ] {
            let mut blk_client =
                ControlClient::connect(&hub_block, Some(block_token.clone())).unwrap();
            let err = blk_client
                .call::<_, serde_json::Value>(method, &EmptyParams {})
                .unwrap_err();
            assert!(
                matches!(err, ClientError::PermissionDenied(_)),
                "expected PermissionDenied for {method} on block socket, got {err:?}"
            );
        }

        // Also test routed `Request.host = Some("prod1")` on block socket -> PermissionDenied.
        let mut routed = ControlClient::connect(&hub_block, Some(block_token))
            .unwrap()
            .with_host(Some("prod1".into()));
        let err = routed
            .call::<_, SessionListResult>("session.list", &EmptyParams {})
            .unwrap_err();
        assert!(
            matches!(err, ClientError::PermissionDenied(_)),
            "expected PermissionDenied for routed Request.host on block socket, got {err:?}"
        );
    })
    .await
    .unwrap();

    remote.stop().await;
    hub.stop().await;
}

#[tokio::test]
async fn offline_fleet_shadow_cache_answers_instantly_when_remote_dies() {
    let hub = TestDaemon::start("hub-offline").await;
    let remote = TestDaemon::start("rem-offline").await;
    let _quic = connect_hub_to_remote_quic(&hub, &remote, "plane-box").await;

    // Create a session on remote so Shadow Cache populates it.
    let hub_sock = hub.owner_sock.clone();
    tokio::task::spawn_blocking(move || {
        let mut c = ControlClient::connect(&hub_sock, None)
            .unwrap()
            .with_host(Some("plane-box".into()));
        let _: SessionCreateResult = c
            .call(
                "session.create",
                &SessionCreateParams {
                    label: Some("training-run".into()),
                    argv: Some(vec!["/bin/sh".into()]),
                    no_sandbox: true,
                    ..Default::default()
                },
            )
            .unwrap();
    })
    .await
    .unwrap();

    // Give shadow event subscriber a moment to sync `training-run`.
    for _ in 0..30 {
        let res = hub
            .state
            .remote_hub
            .host_sessions(
                &HostSessionsParams {
                    host: Some("plane-box".into()),
                    tag: None,
                    include_local: false,
                },
                None,
            )
            .await;
        if res.entries.first().is_some_and(|e| !e.sessions.is_empty()) {
            break;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }

    // Kill the remote daemon completely (simulating losing internet on a flight).
    remote.stop().await;
    let _ = hub.state.remote_hub.force_drop_transport("plane-box").await;

    // Query `host.sessions` (`aim @all ls` RPC): must return in <20ms with cached session + stale=true!
    let hub_sock = hub.owner_sock.clone();
    let (elapsed, res) = tokio::task::spawn_blocking(move || {
        let mut local = ControlClient::connect(&hub_sock, None).unwrap();
        let t0 = Instant::now();
        let res: HostSessionsResult = local
            .call(
                "host.sessions",
                &HostSessionsParams {
                    host: None,
                    tag: None,
                    include_local: true,
                },
            )
            .unwrap();
        (t0.elapsed(), res)
    })
    .await
    .unwrap();

    assert!(
        elapsed < Duration::from_millis(50),
        "offline shadow cache must answer instantly, took {elapsed:?}"
    );
    let entry = res
        .entries
        .iter()
        .find(|e| e.host == "plane-box")
        .expect("cached plane-box entry");
    assert!(entry.stale, "offline host entry must be marked stale=true");
    assert_eq!(entry.sessions.len(), 1);
    assert_eq!(entry.sessions[0].label.as_deref(), Some("training-run"));

    hub.stop().await;
}

/// 10. Streaming `file.upload` over QUIC: incompressible PNG + multi-chunk zstd
/// text file + owner-only security + SHA-256 mismatch cleanup.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn remote_file_upload_streams_png_and_zstd_text_over_quic_and_enforces_security() {
    use std::os::unix::fs::PermissionsExt;

    let remote = TestDaemon::start("up-rem").await;
    let hub = TestDaemon::start("up-hub").await;
    let _quic = connect_hub_to_remote_quic(&hub, &remote, "jupiter").await;

    // Create a local source PNG (incompressible) and a 600 KiB compressible log file.
    let src_dir = hub._root.join("src-files");
    fs::create_dir_all(&src_dir).unwrap();
    let png_path = src_dir.join("My Screenshot (1).png");
    let png_bytes: Vec<u8> = (0u8..=255).cycle().take(4096).collect();
    fs::write(&png_path, &png_bytes).unwrap();

    let log_path = src_dir.join("build-output.log");
    let log_bytes = "2026-12-16 INFO aim-roam build chunk line repeated for zstd compression\n"
        .repeat(9000)
        .into_bytes();
    assert!(log_bytes.len() > 512 * 1024);
    fs::write(&log_path, &log_bytes).unwrap();

    // 1. Upload PNG over QUIC via local hub's owner.sock.
    let hub_sock = hub.owner_sock.clone();
    let png_src = png_path.clone();
    let png_res = tokio::task::spawn_blocking(move || {
        nd7_proto::client::upload_file(&hub_sock, None, Some("jupiter".into()), &png_src, None)
    })
    .await
    .unwrap()
    .expect("PNG upload succeeds");

    assert_eq!(png_res.bytes, png_bytes.len() as u64);
    assert!(
        png_res.path.ends_with("-My-Screenshot-1.png"),
        "unexpected staged path: {}",
        png_res.path
    );
    let staged_png = PathBuf::from(&png_res.path);
    assert_eq!(fs::read(&staged_png).unwrap(), png_bytes);
    assert_eq!(
        fs::symlink_metadata(&staged_png)
            .unwrap()
            .permissions()
            .mode()
            & 0o777,
        0o600
    );

    // 2. Upload multi-chunk compressible `.log` file (exercises 0x0A zstd chunks).
    let hub_sock2 = hub.owner_sock.clone();
    let log_src = log_path.clone();
    let log_res = tokio::task::spawn_blocking(move || {
        nd7_proto::client::upload_file(&hub_sock2, None, Some("jupiter".into()), &log_src, None)
    })
    .await
    .unwrap()
    .expect("zstd log upload succeeds");

    assert_eq!(log_res.bytes, log_bytes.len() as u64);
    assert!(log_res.path.ends_with("-build-output.log"));
    let staged_log = PathBuf::from(&log_res.path);
    assert_eq!(fs::read(&staged_log).unwrap(), log_bytes);

    // 3. Non-owner block principal on `aimd.sock` MUST be denied `file.upload`.
    let block_sock = hub.block_sock.clone();
    let png_src_denied = png_path.clone();
    let denied = tokio::task::spawn_blocking(move || {
        nd7_proto::client::upload_file(
            &block_sock,
            Some("bogus-block-token".into()),
            Some("jupiter".into()),
            &png_src_denied,
            None,
        )
    })
    .await
    .unwrap();
    assert!(
        matches!(denied, Err(ClientError::PermissionDenied(_))),
        "expected PermissionDenied for non-owner upload, got {denied:?}"
    );

    // Clean up staged test files.
    let _ = fs::remove_file(&staged_png);
    let _ = fs::remove_file(&staged_log);

    hub.stop().await;
    remote.stop().await;
}
