//! Aim Roam Edge Hub (`RemoteHub`): persistent multi-machine connection pool,
//! Fleet Shadow Cache, Smart Happy Eyeballs (QUIC roaming + `yamux` SSH-stdio
//! fallback), transparent data-stream splicing, and sleep/wake probing.

pub mod bootstrap;
pub mod quic;
pub mod shadow;
pub mod splicer;
pub mod ssh_config;
pub mod ssh_mux;
pub mod transport;

use std::{
    collections::BTreeMap,
    io,
    path::{Path, PathBuf},
    sync::Arc,
    time::{Duration, Instant},
};

use ed25519_dalek::SigningKey;
use nd7_proto::{
    control::{ErrorCode, MAX_CONTROL_FRAME_BYTES, Request, Response, RpcError, ServerMessage},
    data::{
        FRAME_FILE_CHUNK, FRAME_FILE_CHUNK_ZSTD, FRAME_FILE_END, MAX_FILE_CHUNK_BYTES,
        encode_data_header,
    },
    layout::{SessionSummary, SessionView},
    methods::{
        EmptyParams, HelpAllResult, HostAddParams, HostConnectionState, HostDoctorCheck,
        HostDoctorResult, HostListResult, HostRemoveParams, HostRemoveResult, HostSessionsEntry,
        HostSessionsParams, HostSessionsResult, HostStatusView, HostTransportKind,
        ServerVersionResult, SessionAttachParams, SessionListResult, SessionViewParams,
    },
};
use rand_core::OsRng;
use serde::{Serialize, de::DeserializeOwned};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    sync::{Mutex, RwLock},
};

use self::{
    bootstrap::{resolve_udp_candidates, run_ssh_bootstrap},
    quic::CachedResumeCredential,
    shadow::{ShadowHostState, now_epoch_ms},
    ssh_config::{
        HostConfigEntry, default_hosts_config_path, discover_ssh_config_hosts, load_hosts_config,
        normalize_request_host, resolve_ssh_config, save_hosts_config, validate_host_alias,
        validate_quic_host, validate_ssh_target, with_hosts_config_lock,
    },
    ssh_mux::SshMuxTransport,
    transport::{
        BoxedStream, RemoteTransport, connect_smart, race_quic_bootstrap,
        spawn_network_wake_watcher,
    },
};

const AD_HOC_IDLE_REAP: Duration = Duration::from_secs(30 * 60);

struct HostRecord {
    shadow: ShadowHostState,
    transport: Option<RemoteTransport>,
    resume_cred: Option<CachedResumeCredential>,
    udp_blocked_hint: bool,
    last_activity: Instant,
    event_task: Option<tokio::task::JoinHandle<()>>,
    reconnect_task: Option<tokio::task::JoinHandle<()>>,
}

impl HostRecord {
    fn new(shadow: ShadowHostState) -> Self {
        Self {
            shadow,
            transport: None,
            resume_cred: None,
            udp_blocked_hint: false,
            last_activity: Instant::now(),
            event_task: None,
            reconnect_task: None,
        }
    }
}

/// Multi-machine remote connection pool and shadow cache owned by local `aimd`.
pub struct RemoteHub {
    home: PathBuf,
    config_path: PathBuf,
    config_lock: Mutex<()>,
    client_key: SigningKey,
    hosts: RwLock<BTreeMap<String, Arc<Mutex<HostRecord>>>>,
    wake_task: Mutex<Option<tokio::task::JoinHandle<()>>>,
}

impl RemoteHub {
    pub fn new(home: PathBuf) -> Arc<Self> {
        let config_path = default_hosts_config_path(&home);
        Self::new_with_config_path(home, config_path)
    }

    pub fn new_with_config_path(home: PathBuf, config_path: PathBuf) -> Arc<Self> {
        let mut initial = BTreeMap::new();
        if let Ok(cfg) = load_hosts_config(&config_path) {
            for (name, entry) in cfg.hosts {
                let shadow = ShadowHostState::new(
                    name.clone(),
                    entry.ssh_target,
                    entry.autoconnect,
                    false,
                    entry.tags,
                    entry.quic_port,
                    entry.quic_host,
                );
                initial.insert(name, Arc::new(Mutex::new(HostRecord::new(shadow))));
            }
        }
        Arc::new(Self {
            home,
            config_path,
            config_lock: Mutex::new(()),
            client_key: SigningKey::generate(&mut OsRng),
            hosts: RwLock::new(initial),
            wake_task: Mutex::new(None),
        })
    }

    /// Starts background sleep/wake + network-interface monitoring and triggers
    /// autoconnect for hosts with `autoconnect = true`.
    pub fn start_background_tasks(self: &Arc<Self>) {
        let hub_wake = Arc::clone(self);
        let wake_handle = spawn_network_wake_watcher(move |_reason| {
            let hub = Arc::clone(&hub_wake);
            tokio::spawn(async move {
                hub.handle_network_or_wake_event().await;
            });
        });
        if let Ok(mut guard) = self.wake_task.try_lock() {
            *guard = Some(wake_handle);
        }

        // Autoconnect configured hosts asynchronously.
        let hub_auto = Arc::clone(self);
        tokio::spawn(async move {
            let names: Vec<String> = {
                let map = hub_auto.hosts.read().await;
                let mut out = Vec::new();
                for (name, rec) in map.iter() {
                    if rec.lock().await.shadow.autoconnect {
                        out.push(name.clone());
                    }
                }
                out
            };
            for name in names {
                let hub_c = Arc::clone(&hub_auto);
                tokio::spawn(async move {
                    let _ = hub_c.connect_host(&name).await;
                });
            }
        });

        // Periodic idle reaper for ad-hoc hosts with 0 recent activity.
        let hub_reap = Arc::clone(self);
        tokio::spawn(async move {
            loop {
                tokio::time::sleep(Duration::from_secs(60)).await;
                hub_reap.reap_idle_ad_hoc().await;
            }
        });
    }

    /// Stops all remote transports and background tasks cleanly on daemon shutdown.
    pub async fn shutdown(&self) {
        if let Some(h) = self.wake_task.lock().await.take() {
            h.abort();
        }
        let recs: Vec<Arc<Mutex<HostRecord>>> = self.hosts.read().await.values().cloned().collect();
        for rec in recs {
            let mut g = rec.lock().await;
            if let Some(h) = g.event_task.take() {
                h.abort();
            }
            if let Some(h) = g.reconnect_task.take() {
                h.abort();
            }
            if let Some(t) = g.transport.take() {
                t.close().await;
            }
            g.shadow.state = HostConnectionState::Disconnected;
            g.shadow.transport = HostTransportKind::None;
        }
    }

    pub fn client_signing_key(&self) -> &SigningKey {
        &self.client_key
    }

    /// Test & direct-connect seam: registers a host backed by an already-connected
    /// `RemoteTransport` (e.g., loopback QUIC or in-memory `yamux`) and starts its
    /// Shadow Cache event subscriber.
    pub async fn attach_direct_transport(
        self: &Arc<Self>,
        name: &str,
        transport: RemoteTransport,
        resume_cred: Option<CachedResumeCredential>,
    ) -> Result<HostStatusView, RpcError> {
        let rec = self.ensure_host_record(name, false).await?;
        self.install_connected_transport(&rec, name, transport, resume_cred)
            .await;
        Ok(rec.lock().await.shadow.to_status_view())
    }

    /// Forces a host's active transport to drop (keeping its `ResumeCredential`)
    /// so chaos tests can verify Tier-2 Zero-SSH QUIC Resume and stream splicing!
    pub async fn force_drop_transport(&self, name: &str) -> bool {
        let key = normalize_request_host(name).unwrap_or_else(|_| name.to_owned());
        let rec = self.hosts.read().await.get(&key).cloned();
        let Some(rec) = rec else {
            return false;
        };
        let mut g = rec.lock().await;
        if let Some(t) = g.transport.take() {
            t.close().await;
            g.shadow.state = HostConnectionState::Reconnecting;
            g.shadow.transport = HostTransportKind::None;
            return true;
        }
        false
    }

    async fn ensure_host_record(
        &self,
        raw_host: &str,
        ad_hoc_if_missing: bool,
    ) -> Result<Arc<Mutex<HostRecord>>, RpcError> {
        let key = normalize_request_host(raw_host)
            .map_err(|e| RpcError::new(ErrorCode::InvalidParams, e))?;

        if let Some(existing) = self.hosts.read().await.get(&key).cloned() {
            existing.lock().await.last_activity = Instant::now();
            return Ok(existing);
        }

        let mut map = self.hosts.write().await;
        if let Some(existing) = map.get(&key).cloned() {
            existing.lock().await.last_activity = Instant::now();
            return Ok(existing);
        }
        let shadow = ShadowHostState::new(
            key.clone(),
            key.clone(),
            false,
            ad_hoc_if_missing,
            Vec::new(),
            None,
            None,
        );
        let rec = Arc::new(Mutex::new(HostRecord::new(shadow)));
        map.insert(key, Arc::clone(&rec));
        Ok(rec)
    }

    // ========================================================================
    // Owner-only `host.*` RPC handlers
    // ========================================================================

    pub async fn host_list(&self) -> HostListResult {
        let mut out_map: BTreeMap<String, HostStatusView> = BTreeMap::new();
        {
            let map = self.hosts.read().await;
            for (name, rec) in map.iter() {
                let mut g = rec.lock().await;
                if let Some((rtt, closed)) =
                    g.transport.as_ref().map(|t| (t.rtt_ms(), t.is_closed()))
                {
                    if let Some(rtt) = rtt {
                        g.shadow.rtt_ms = Some(rtt);
                    }
                    if closed && g.shadow.state == HostConnectionState::Connected {
                        g.shadow.state = HostConnectionState::Reconnecting;
                    }
                }
                out_map.insert(name.clone(), g.shadow.to_status_view());
            }
        }
        let ignored_ssh_hosts = load_hosts_config(&self.config_path)
            .map(|c| c.ignored_ssh_hosts)
            .unwrap_or_default();
        // Merge read-only `~/.ssh/config` discovered aliases not yet in `hosts.toml`
        // and not explicitly hidden by the user.
        for alias in discover_ssh_config_hosts(&self.home) {
            if ignored_ssh_hosts.contains(&alias) {
                continue;
            }
            out_map.entry(alias.clone()).or_insert_with(|| {
                ShadowHostState::new(alias.clone(), alias, false, true, Vec::new(), None, None)
                    .to_status_view()
            });
        }
        HostListResult {
            hosts: out_map.into_values().collect(),
        }
    }

    pub async fn host_add(&self, params: HostAddParams) -> Result<HostStatusView, RpcError> {
        let name = validate_host_alias(&params.name)
            .map_err(|e| RpcError::new(ErrorCode::InvalidParams, e))?;
        let ssh_target = validate_ssh_target(&params.ssh_target)
            .map_err(|e| RpcError::new(ErrorCode::InvalidParams, e))?;
        let quic_host = match params.quic_host.as_deref() {
            Some(raw) => Some(
                validate_quic_host(raw)
                    .map_err(|e| RpcError::new(ErrorCode::InvalidParams, e))?,
            ),
            None => None,
        };

        let entry = HostConfigEntry {
            ssh_target: ssh_target.clone(),
            autoconnect: params.autoconnect,
            quic_port: params.quic_port,
            quic_host: quic_host.clone(),
            tags: params.tags.clone(),
        };

        let _cfg_guard = self.config_lock.lock().await;
        let config_path = self.config_path.clone();
        let name_for_cfg = name.clone();
        tokio::task::spawn_blocking(move || {
            with_hosts_config_lock(&config_path, || {
                let mut cfg = load_hosts_config(&config_path).map_err(|e| {
                    io::Error::new(e.kind(), format!("failed reading hosts.toml: {e}"))
                })?;
                cfg.ignored_ssh_hosts.remove(&name_for_cfg);
                cfg.hosts.insert(name_for_cfg, entry);
                save_hosts_config(&config_path, &cfg).map_err(|e| {
                    io::Error::new(e.kind(), format!("failed saving hosts.toml: {e}"))
                })
            })
        })
        .await
        .map_err(|e| RpcError::new(ErrorCode::Internal, format!("hosts.toml task failed: {e}")))?
        .map_err(|e| RpcError::new(ErrorCode::Internal, e.to_string()))?;

        let rec = {
            let mut map = self.hosts.write().await;
            if let Some(existing) = map.get(&name).cloned() {
                let mut g = existing.lock().await;
                if g.shadow.ssh_target != ssh_target
                    || g.shadow.quic_host != quic_host
                    || g.shadow.quic_port != params.quic_port
                {
                    g.resume_cred = None;
                    g.udp_blocked_hint = false;
                }
                g.shadow.ssh_target = ssh_target;
                g.shadow.autoconnect = params.autoconnect;
                g.shadow.ad_hoc = false;
                g.shadow.tags = params.tags;
                g.shadow.quic_port = params.quic_port;
                g.shadow.quic_host = quic_host;
                existing.clone()
            } else {
                let shadow = ShadowHostState::new(
                    name.clone(),
                    ssh_target,
                    params.autoconnect,
                    false,
                    params.tags,
                    params.quic_port,
                    quic_host,
                );
                let r = Arc::new(Mutex::new(HostRecord::new(shadow)));
                map.insert(name, Arc::clone(&r));
                r
            }
        };
        drop(_cfg_guard);
        let view = rec.lock().await.shadow.to_status_view();
        Ok(view)
    }

    pub async fn host_remove(
        &self,
        params: HostRemoveParams,
    ) -> Result<HostRemoveResult, RpcError> {
        let name = validate_host_alias(&params.name)
            .map_err(|e| RpcError::new(ErrorCode::InvalidParams, e))?;

        let _cfg_guard = self.config_lock.lock().await;
        let home = self.home.clone();
        let config_path = self.config_path.clone();
        let name_for_cfg = name.clone();
        let (removed_cfg, added_ignored) = tokio::task::spawn_blocking(move || {
            let is_discovered_ssh = discover_ssh_config_hosts(&home)
                .iter()
                .any(|alias| alias == &name_for_cfg);
            with_hosts_config_lock(&config_path, || {
                let mut cfg = load_hosts_config(&config_path).map_err(|e| {
                    io::Error::new(e.kind(), format!("failed reading hosts.toml: {e}"))
                })?;
                let removed_cfg = cfg.hosts.remove(&name_for_cfg).is_some();
                let added_ignored =
                    is_discovered_ssh && cfg.ignored_ssh_hosts.insert(name_for_cfg);
                if removed_cfg || added_ignored {
                    save_hosts_config(&config_path, &cfg).map_err(|e| {
                        io::Error::new(e.kind(), format!("failed saving hosts.toml: {e}"))
                    })?;
                }
                Ok((removed_cfg, added_ignored))
            })
        })
        .await
        .map_err(|e| RpcError::new(ErrorCode::Internal, format!("hosts.toml task failed: {e}")))?
        .map_err(|e| RpcError::new(ErrorCode::Internal, e.to_string()))?;

        let removed_mem = self.hosts.write().await.remove(&name);
        drop(_cfg_guard);
        if let Some(rec) = removed_mem {
            let mut g = rec.lock().await;
            if let Some(h) = g.event_task.take() {
                h.abort();
            }
            if let Some(h) = g.reconnect_task.take() {
                h.abort();
            }
            if let Some(t) = g.transport.take() {
                t.close().await;
            }
            return Ok(HostRemoveResult {
                removed: true,
                name,
            });
        }
        Ok(HostRemoveResult {
            removed: removed_cfg || added_ignored,
            name,
        })
    }

    pub async fn connect_host(
        self: &Arc<Self>,
        raw_host: &str,
    ) -> Result<HostStatusView, RpcError> {
        let rec = self.ensure_host_record(raw_host, true).await?;
        let (name, ssh_target, quic_port, quic_host, cached_resume, udp_blocked) = {
            let mut g = rec.lock().await;
            if let Some(ref t) = g.transport
                && !t.is_closed()
            {
                return Ok(g.shadow.to_status_view());
            }
            g.shadow.state = HostConnectionState::Connecting;
            g.shadow.last_error = None;
            (
                g.shadow.name.clone(),
                g.shadow.ssh_target.clone(),
                g.shadow.quic_port,
                g.shadow.quic_host.clone(),
                g.resume_cred.clone(),
                g.udp_blocked_hint,
            )
        };

        let outcome = match connect_smart(
            &ssh_target,
            quic_port,
            quic_host.as_deref(),
            cached_resume.as_ref(),
            udp_blocked,
            &self.client_key,
        )
        .await
        {
            Ok(o) => o,
            Err(err_msg) => {
                let mut g = rec.lock().await;
                g.shadow.state = if err_msg.to_ascii_lowercase().contains("permission denied")
                    || err_msg.to_ascii_lowercase().contains("auth")
                {
                    HostConnectionState::AuthFailed
                } else {
                    HostConnectionState::Disconnected
                };
                g.shadow.last_error = Some(err_msg.clone());
                return Err(RpcError::new(ErrorCode::Internal, err_msg));
            }
        };

        let still_present = self
            .hosts
            .read()
            .await
            .get(&name)
            .is_some_and(|cur| Arc::ptr_eq(cur, &rec));
        if !still_present {
            outcome.transport.close().await;
            return Err(RpcError::new(
                ErrorCode::NotFound,
                format!("host `{name}` was removed while connecting"),
            ));
        }

        {
            let mut g = rec.lock().await;
            g.udp_blocked_hint = outcome.udp_blocked;
            if let Some(ref boot) = outcome.bootstrap_info {
                g.shadow.server_version = Some(boot.server_version.clone());
                g.shadow.os = Some(boot.os.clone());
                g.shadow.arch = Some(boot.arch.clone());
                g.shadow.linger_enabled = boot.linger_enabled;
            }
        }

        self.install_connected_transport(&rec, &name, outcome.transport, outcome.resume_cred)
            .await;

        let still_present_after_install = self
            .hosts
            .read()
            .await
            .get(&name)
            .is_some_and(|cur| Arc::ptr_eq(cur, &rec));
        if !still_present_after_install {
            let mut g = rec.lock().await;
            if let Some(h) = g.event_task.take() {
                h.abort();
            }
            if let Some(h) = g.reconnect_task.take() {
                h.abort();
            }
            if let Some(t) = g.transport.take() {
                t.close().await;
            }
            return Err(RpcError::new(
                ErrorCode::NotFound,
                format!("host `{name}` was removed while connecting"),
            ));
        }

        let view = rec.lock().await.shadow.to_status_view();
        Ok(view)
    }

    pub async fn disconnect_host(&self, raw_host: &str) -> Result<HostStatusView, RpcError> {
        let key = normalize_request_host(raw_host)
            .map_err(|e| RpcError::new(ErrorCode::InvalidParams, e))?;
        let Some(rec) = self.hosts.read().await.get(&key).cloned() else {
            return Err(RpcError::new(
                ErrorCode::NotFound,
                format!("host `{key}` is not active"),
            ));
        };
        let mut g = rec.lock().await;
        if let Some(h) = g.event_task.take() {
            h.abort();
        }
        if let Some(h) = g.reconnect_task.take() {
            h.abort();
        }
        if let Some(t) = g.transport.take() {
            t.close().await;
        }
        g.shadow.state = HostConnectionState::Disconnected;
        g.shadow.transport = HostTransportKind::None;
        Ok(g.shadow.to_status_view())
    }

    pub async fn probe_host(self: &Arc<Self>, raw_host: &str) -> Result<HostStatusView, RpcError> {
        let key = normalize_request_host(raw_host)
            .map_err(|e| RpcError::new(ErrorCode::InvalidParams, e))?;
        let Some(rec) = self.hosts.read().await.get(&key).cloned() else {
            return self.connect_host(&key).await;
        };
        let transport = {
            let mut g = rec.lock().await;
            g.udp_blocked_hint = false;
            g.transport.clone()
        };
        if let Some(t) = transport {
            if t.probe_or_migrate().await.is_ok() {
                let mut g = rec.lock().await;
                if let Some(rtt) = t.rtt_ms() {
                    g.shadow.rtt_ms = Some(rtt);
                }
                g.shadow.last_seen_ms = Some(now_epoch_ms());
                return Ok(g.shadow.to_status_view());
            }
            let mut g = rec.lock().await;
            if let Some(old) = g.transport.take() {
                old.close().await;
            }
        }
        self.connect_host(&key).await
    }

    pub async fn host_doctor(&self, raw_host: &str) -> Result<HostDoctorResult, RpcError> {
        let rec = self.ensure_host_record(raw_host, true).await?;
        let (name, ssh_target, quic_port, quic_host) = {
            let g = rec.lock().await;
            (
                g.shadow.name.clone(),
                g.shadow.ssh_target.clone(),
                g.shadow.quic_port,
                g.shadow.quic_host.clone(),
            )
        };

        let mut checks = Vec::new();
        let target_c = ssh_target.clone();
        let resolved = tokio::task::spawn_blocking(move || resolve_ssh_config(&target_c))
            .await
            .map_err(|e| RpcError::new(ErrorCode::Internal, e.to_string()))?;

        checks.push(HostDoctorCheck {
            name: "ssh_config".into(),
            ok: true,
            detail: format!(
                "hostname={} port={} proxy={}",
                resolved.hostname,
                resolved.port.unwrap_or(22),
                if resolved.has_proxy { "yes" } else { "no" }
            ),
            hint: resolved.has_proxy.then(|| {
                "ProxyJump/ProxyCommand active: Aim Roam races direct QUIC (public/Tailscale/quic_host) and falls back to yamux SSH-Mux".into()
            }),
        });

        let boot_res = run_ssh_bootstrap(&ssh_target, quic_port).await;
        let mut winning_transport = HostTransportKind::None;
        let mut measured_rtt = None;

        let mut file_upload_supported: Option<bool> = None;
        match boot_res {
            Ok(ticket) => {
                checks.push(HostDoctorCheck {
                    name: "ssh_bootstrap".into(),
                    ok: true,
                    detail: format!(
                        "remote aimd {} ({}/{}) protocol v{} quic_port={}",
                        ticket.server_version,
                        ticket.os,
                        ticket.arch,
                        ticket.protocol_version,
                        ticket.quic_port
                    ),
                    hint: None,
                });

                if ticket.os == "linux" {
                    let linger_ok = ticket.linger_enabled != Some(false);
                    checks.push(HostDoctorCheck {
                        name: "linux_linger".into(),
                        ok: linger_ok,
                        detail: match ticket.linger_enabled {
                            Some(true) => "systemd-logind Linger=yes (sessions survive logout)".into(),
                            Some(false) => "systemd-logind Linger=no (logout may kill aimd)".into(),
                            None => "non-systemd Linux init".into(),
                        },
                        hint: (!linger_ok).then(|| {
                            "Run `sudo loginctl enable-linger $USER` on the remote host so aimd persists across SSH logout".into()
                        }),
                    });
                }

                let candidates = resolve_udp_candidates(&resolved, quic_host.as_deref(), &ticket);
                let start = Instant::now();
                match race_quic_bootstrap(
                    &candidates,
                    &ticket.cert_spki_sha256,
                    &ticket.bootstrap_token,
                    &self.client_key,
                    Duration::from_millis(1500),
                )
                .await
                {
                    Ok((quic, _cred)) => {
                        let rtt = quic.rtt_ms().unwrap_or(start.elapsed().as_millis() as u32);
                        winning_transport = HostTransportKind::Quic;
                        measured_rtt = Some(rtt);
                        let addr = quic.remote_addr();
                        if let Ok(stream) = quic.open_stream().await {
                            file_upload_supported =
                                Some(probe_file_upload_support(Box::pin(stream)).await);
                        }
                        quic.close();
                        checks.push(HostDoctorCheck {
                            name: "quic_udp".into(),
                            ok: true,
                            detail: format!("QUIC roaming reachable at {addr} (rtt ~{rtt} ms)"),
                            hint: None,
                        });
                    }
                    Err(e) => {
                        checks.push(HostDoctorCheck {
                            name: "quic_udp".into(),
                            ok: false,
                            detail: format!("UDP QUIC blocked/unreachable ({e})"),
                            hint: Some(
                                "Aim Roam automatically falls back to yamux SSH-Mux; open UDP port or use Tailscale/WireGuard for QUIC roaming".into(),
                            ),
                        });
                    }
                }
            }
            Err(e) => {
                checks.push(HostDoctorCheck {
                    name: "ssh_bootstrap".into(),
                    ok: false,
                    detail: e,
                    hint: Some(
                        "Verify `ssh <host>` works non-interactively and `aimd` is in PATH / ~/.local/bin".into(),
                    ),
                });
            }
        }

        if winning_transport == HostTransportKind::None {
            let start = Instant::now();
            match SshMuxTransport::connect_ssh(&ssh_target).await {
                Ok(mux) => {
                    let rtt = mux
                        .ping_once()
                        .await
                        .unwrap_or(start.elapsed().as_millis() as u32);
                    winning_transport = HostTransportKind::SshMux;
                    measured_rtt = Some(rtt);
                    if let Ok(stream) = mux.open_stream().await {
                        file_upload_supported =
                            Some(probe_file_upload_support(Box::pin(stream)).await);
                    }
                    mux.close().await;
                    checks.push(HostDoctorCheck {
                        name: "ssh_mux_fallback".into(),
                        ok: true,
                        detail: format!("yamux SSH-stdio fallback working (rtt ~{rtt} ms)"),
                        hint: None,
                    });
                }
                Err(e) => {
                    checks.push(HostDoctorCheck {
                        name: "ssh_mux_fallback".into(),
                        ok: false,
                        detail: e,
                        hint: Some("Check SSH key auth (`ssh -o BatchMode=yes <host>`) and remote `aimd` binary".into()),
                    });
                }
            }
        }

        if let Some(supported) = file_upload_supported {
            checks.push(HostDoctorCheck {
                name: "file_upload".into(),
                ok: supported,
                detail: if supported {
                    "remote aimd supports streaming file.upload (drag-and-drop & paste)".into()
                } else {
                    "remote aimd does not expose file.upload yet".into()
                },
                hint: (!supported).then(|| {
                    "Upgrade `aimd` on the remote host to enable remote drag-and-drop uploads"
                        .into()
                }),
            });
        }

        Ok(HostDoctorResult {
            host: name,
            ssh_target,
            transport: winning_transport,
            rtt_ms: measured_rtt,
            checks,
        })
    }

    /// Returns instant shadow-cached session summaries across all (or tagged) hosts.
    /// Never blocks on network I/O — works offline on a plane!
    pub async fn host_sessions(
        &self,
        params: &HostSessionsParams,
        local_sessions: Option<Vec<SessionSummary>>,
    ) -> HostSessionsResult {
        let mut entries = Vec::new();
        if params.include_local
            && params.tag.is_none()
            && params.host.is_none()
            && let Some(local) = local_sessions
        {
            entries.push(HostSessionsEntry {
                host: "local".to_owned(),
                is_local: true,
                state: HostConnectionState::Connected,
                transport: HostTransportKind::None,
                rtt_ms: Some(0),
                last_seen_ms: Some(now_epoch_ms()),
                stale: false,
                sessions: local,
                last_error: None,
            });
        }

        let map = self.hosts.read().await;
        for (name, rec) in map.iter() {
            let g = rec.lock().await;
            if let Some(ref want) = params.host
                && name != want
            {
                continue;
            }
            if let Some(ref want_tag) = params.tag
                && !g.shadow.tags.iter().any(|t| t == want_tag)
            {
                continue;
            }
            entries.push(g.shadow.to_sessions_entry());
        }

        HostSessionsResult { entries }
    }

    // ========================================================================
    // Transparent RPC / Event / Data Forwarding
    // ========================================================================

    pub async fn host_transport_snapshot(&self, host: &str) -> (HostTransportKind, Option<u32>) {
        let key = normalize_request_host(host).unwrap_or_else(|_| host.to_owned());
        let rec = self.hosts.read().await.get(&key).cloned();
        let Some(rec) = rec else {
            return (HostTransportKind::None, None);
        };
        let g = rec.lock().await;
        (g.shadow.transport, g.shadow.rtt_ms)
    }

    /// Opens a fresh logical stream to `host` (connecting on demand, or attempting
    /// Tier-2 Zero-SSH QUIC Resume / full reconnect if the transport dropped).
    pub async fn open_host_stream(
        self: &Arc<Self>,
        raw_host: &str,
    ) -> Result<BoxedStream, RpcError> {
        let rec = self.ensure_host_record(raw_host, true).await?;
        let existing = {
            let mut g = rec.lock().await;
            g.last_activity = Instant::now();
            g.transport.clone()
        };

        if let Some(t) = existing
            && !t.is_closed()
            && let Ok(stream) = t.open_stream().await
        {
            return Ok(stream);
        }

        // Attempt fast Tier-2 Zero-SSH QUIC Resume if we hold a cached credential!
        let cached_resume = rec.lock().await.resume_cred.clone();
        if let Some(cred) = cached_resume
            && let Ok((quic, rotated)) = self::quic::QuicTransport::connect_resume(
                &cred,
                &self.client_key,
                transport::TIER2_RESUME_TIMEOUT,
            )
            .await
        {
            let name = rec.lock().await.shadow.name.clone();
            let t = RemoteTransport::Quic(quic);
            self.install_connected_transport(&rec, &name, t.clone(), Some(rotated))
                .await;
            if let Ok(stream) = t.open_stream().await {
                return Ok(stream);
            }
        }

        // Full smart connect (SSH bootstrap -> Happy Eyeballs QUIC vs SSH-Mux).
        self.connect_host(raw_host).await?;
        let t = rec.lock().await.transport.clone().ok_or_else(|| {
            RpcError::new(
                ErrorCode::Internal,
                format!("host `{raw_host}` disconnected"),
            )
        })?;
        t.open_stream().await.map_err(|e| {
            RpcError::new(
                ErrorCode::Internal,
                format!("remote stream open failed: {e}"),
            )
        })
    }

    /// Forwards a single JSON-RPC `Request` to `raw_host`, stripping `host`/`token`
    /// on the remote wire (remote `aimd` runs as authenticated `Principal::Owner`).
    pub async fn forward_rpc(self: &Arc<Self>, raw_host: &str, mut req: Request) -> Response {
        let orig_id = req.id;
        req.host = None;
        req.token = None;

        let max_attempts = if req.method == "server.stop" { 1 } else { 2 };
        for attempt in 0..max_attempts {
            let mut stream = match self.open_host_stream(raw_host).await {
                Ok(s) => s,
                Err(err) => return Response::err(orig_id, err),
            };
            match send_and_recv_rpc(&mut stream, &req).await {
                Ok(mut resp) => {
                    resp.id = orig_id;
                    // Refresh local Shadow Cache synchronously for mutating session RPCs
                    // so an immediate `aim @all ls` reflects the new session without delay.
                    if resp.error.is_none()
                        && matches!(
                            req.method.as_str(),
                            "session.create"
                                | "session.destroy"
                                | "session.set_label"
                                | "session.new_window"
                                | "session.new_split"
                                | "session.close_window"
                                | "block.close"
                        )
                    {
                        let key = normalize_request_host(raw_host)
                            .unwrap_or_else(|_| raw_host.to_owned());
                        if let Some(rec) = self.hosts.read().await.get(&key).cloned() {
                            let transport = rec.lock().await.transport.clone();
                            if let Some(t) = transport {
                                let _ = refresh_shadow_snapshot(&t, &rec).await;
                            }
                        }
                    }
                    return resp;
                }
                Err(e) if attempt + 1 < max_attempts => {
                    // Stale connection; drop it and retry once seamlessly.
                    self.mark_transport_broken(raw_host, &e.to_string()).await;
                    continue;
                }
                Err(e) => {
                    self.mark_transport_broken(raw_host, &e.to_string()).await;
                    return Response::err(
                        orig_id,
                        RpcError::new(
                            ErrorCode::Internal,
                            format!("remote RPC `{}` to `{raw_host}` failed: {e}", req.method),
                        ),
                    );
                }
            }
        }
        Response::err(
            orig_id,
            RpcError::new(ErrorCode::Internal, "remote RPC retry exhausted"),
        )
    }

    /// Proxies a `session.attach` subscription to `raw_host` and forwards incoming
    /// `EventFrame`s onto `out_tx`.
    pub async fn forward_session_attach(
        self: &Arc<Self>,
        raw_host: &str,
        req_id: u64,
        params: SessionAttachParams,
        out_tx: tokio::sync::mpsc::Sender<Vec<u8>>,
    ) -> Result<(Response, tokio::task::JoinHandle<()>), RpcError> {
        let mut stream = self.open_host_stream(raw_host).await?;
        let remote_req = Request {
            id: req_id,
            method: "session.attach".to_owned(),
            params: serde_json::to_value(params)
                .map_err(|e| RpcError::new(ErrorCode::Internal, e.to_string()))?,
            token: None,
            host: None,
        };
        write_json_frame(&mut stream, &remote_req)
            .await
            .map_err(|e| {
                RpcError::new(
                    ErrorCode::Internal,
                    format!("remote attach write failed: {e}"),
                )
            })?;

        let first_msg: ServerMessage = read_json_frame(&mut stream).await.map_err(|e| {
            RpcError::new(
                ErrorCode::Internal,
                format!("remote attach read failed: {e}"),
            )
        })?;
        let resp = match first_msg {
            ServerMessage::Response(r) => r,
            ServerMessage::Event(_) => {
                return Err(RpcError::new(
                    ErrorCode::Internal,
                    "unexpected event before session.attach ack",
                ));
            }
        };

        let task = tokio::spawn(async move {
            let mut buf = Vec::with_capacity(4096);
            while let Ok(Some(raw)) = read_raw_control_frame(&mut stream, &mut buf).await {
                if out_tx.send(raw).await.is_err() {
                    break;
                }
            }
        });
        Ok((resp, task))
    }

    pub fn trigger_reconnect<'a>(
        self: &'a Arc<Self>,
        raw_host: &'a str,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send + 'a>> {
        Box::pin(async move {
            let key = normalize_request_host(raw_host).unwrap_or_else(|_| raw_host.to_owned());
            let rec = self.hosts.read().await.get(&key).cloned();
            let Some(rec) = rec else {
                return;
            };
            let mut g = rec.lock().await;
            if let Some(t) = g.transport.take() {
                t.close().await;
            }
            g.shadow.state = HostConnectionState::Reconnecting;
            g.shadow.transport = HostTransportKind::None;
            if g.reconnect_task.as_ref().is_some_and(|h| !h.is_finished()) {
                return;
            }
            let hub = Arc::clone(self);
            let host_name = g.shadow.name.clone();
            g.reconnect_task = Some(tokio::spawn(async move {
                let delays = [250u64, 500, 1000, 2000, 5000];
                for (idx, ms) in delays.iter().enumerate() {
                    tokio::time::sleep(Duration::from_millis(*ms)).await;
                    if hub.connect_host(&host_name).await.is_ok() {
                        return;
                    }
                    if idx == delays.len() - 1 {
                        // Keep retrying slowly for autoconnect hosts; ad-hoc hosts stop after backoff.
                        let auto = hub.hosts.read().await.get(&host_name).cloned();
                        if let Some(r) = auto
                            && !r.lock().await.shadow.autoconnect
                        {
                            return;
                        }
                    }
                }
            }));
        })
    }

    // ========================================================================
    // Internal lifecycle & Shadow Cache sync
    // ========================================================================

    async fn install_connected_transport(
        self: &Arc<Self>,
        rec: &Arc<Mutex<HostRecord>>,
        host_name: &str,
        transport: RemoteTransport,
        resume_cred: Option<CachedResumeCredential>,
    ) {
        let kind = transport.kind();
        let rtt = transport.rtt_ms();
        {
            let mut g = rec.lock().await;
            if let Some(old_ev) = g.event_task.take() {
                old_ev.abort();
            }
            if let Some(old_rc) = g.reconnect_task.take() {
                old_rc.abort();
            }
            if let Some(old_t) = g.transport.take() {
                old_t.close().await;
            }
            if g.shadow.last_seen_ms.is_some() {
                g.shadow.reconnect_count = g.shadow.reconnect_count.saturating_add(1);
            }
            g.transport = Some(transport.clone());
            if let Some(cred) = resume_cred {
                g.resume_cred = Some(cred);
            }
            g.shadow.state = HostConnectionState::Connected;
            g.shadow.transport = kind;
            g.shadow.rtt_ms = rtt;
            g.shadow.last_seen_ms = Some(now_epoch_ms());
            g.shadow.last_error = None;
            g.last_activity = Instant::now();
        }

        // Populate initial version + session snapshot before returning so immediate
        // `host.list` / `host.sessions` queries see fresh state right away.
        let _ = refresh_shadow_snapshot(&transport, rec).await;

        // Spawn background `session.attach` event subscriber keeping ShadowCache live.
        let hub = Arc::clone(self);
        let rec_c = Arc::clone(rec);
        let name_owned = host_name.to_owned();
        let ev_handle = tokio::spawn(async move {
            run_shadow_event_loop(hub, rec_c, name_owned, transport).await;
        });
        rec.lock().await.event_task = Some(ev_handle);
    }

    async fn mark_transport_broken(&self, raw_host: &str, reason: &str) {
        let key = normalize_request_host(raw_host).unwrap_or_else(|_| raw_host.to_owned());
        if let Some(rec) = self.hosts.read().await.get(&key).cloned() {
            let mut g = rec.lock().await;
            if let Some(t) = g.transport.take() {
                t.close().await;
            }
            g.shadow.state = HostConnectionState::Reconnecting;
            g.shadow.transport = HostTransportKind::None;
            g.shadow.last_error = Some(reason.to_owned());
        }
    }

    async fn handle_network_or_wake_event(self: &Arc<Self>) {
        let active_names: Vec<String> = {
            let map = self.hosts.read().await;
            let mut names = Vec::new();
            for (name, rec) in map.iter() {
                let mut g = rec.lock().await;
                g.udp_blocked_hint = false;
                if g.transport.is_some()
                    || g.shadow.state == HostConnectionState::Reconnecting
                    || g.shadow.autoconnect
                {
                    names.push(name.clone());
                }
            }
            names
        };
        for name in active_names {
            let hub = Arc::clone(self);
            tokio::spawn(async move {
                let _ = hub.probe_host(&name).await;
            });
        }
    }

    async fn reap_idle_ad_hoc(&self) {
        let recs: Vec<Arc<Mutex<HostRecord>>> = self.hosts.read().await.values().cloned().collect();
        for rec in recs {
            let mut g = rec.lock().await;
            if g.shadow.ad_hoc
                && !g.shadow.autoconnect
                && g.transport.is_some()
                && g.last_activity.elapsed() >= AD_HOC_IDLE_REAP
            {
                if let Some(h) = g.event_task.take() {
                    h.abort();
                }
                if let Some(t) = g.transport.take() {
                    t.close().await;
                }
                g.shadow.state = HostConnectionState::Disconnected;
                g.shadow.transport = HostTransportKind::None;
            }
        }
    }
}

async fn refresh_shadow_snapshot(
    transport: &RemoteTransport,
    rec: &Arc<Mutex<HostRecord>>,
) -> io::Result<()> {
    let mut stream = transport.open_stream().await?;
    let ver_req = Request {
        id: 1,
        method: "server.version".to_owned(),
        params: serde_json::to_value(EmptyParams {}).unwrap_or_default(),
        token: None,
        host: None,
    };
    if let Ok(resp) = send_and_recv_rpc(&mut stream, &ver_req).await
        && let Some(val) = resp.result
        && let Ok(ver) = serde_json::from_value::<ServerVersionResult>(val)
    {
        rec.lock().await.shadow.apply_server_version(&ver);
    }

    let list_req = Request {
        id: 2,
        method: "session.list".to_owned(),
        params: serde_json::to_value(EmptyParams {}).unwrap_or_default(),
        token: None,
        host: None,
    };
    let list_resp = send_and_recv_rpc(&mut stream, &list_req).await?;
    let list: SessionListResult = serde_json::from_value(list_resp.result.unwrap_or_default())
        .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))?;

    let mut views = Vec::with_capacity(list.sessions.len());
    for (next_id, summary) in (3u64..).zip(list.sessions.iter()) {
        let v_req = Request {
            id: next_id,
            method: "session.view".to_owned(),
            params: serde_json::to_value(SessionViewParams {
                session: summary.id,
            })
            .unwrap_or_default(),
            token: None,
            host: None,
        };
        if let Ok(v_resp) = send_and_recv_rpc(&mut stream, &v_req).await
            && let Some(val) = v_resp.result
            && let Ok(view) = serde_json::from_value::<SessionView>(val)
        {
            views.push(view);
        }
    }

    let mut g = rec.lock().await;
    let cur_seq = g.shadow.last_event_seq;
    g.shadow.apply_full_snapshot(list.sessions, views, cur_seq);
    if let Some(rtt) = transport.rtt_ms() {
        g.shadow.rtt_ms = Some(rtt);
    }
    Ok(())
}

async fn run_shadow_event_loop(
    hub: Arc<RemoteHub>,
    rec: Arc<Mutex<HostRecord>>,
    host_name: String,
    transport: RemoteTransport,
) {
    let Ok(mut stream) = transport.open_stream().await else {
        return;
    };
    let req = Request {
        id: 1,
        method: "session.attach".to_owned(),
        params: serde_json::to_value(SessionAttachParams {
            session: None,
            all: true,
        })
        .unwrap_or_default(),
        token: None,
        host: None,
    };
    if write_json_frame(&mut stream, &req).await.is_err() {
        return;
    }
    let Ok(ServerMessage::Response(ack)) = read_json_frame::<_, ServerMessage>(&mut stream).await
    else {
        return;
    };
    if let Some(val) = ack.result
        && let Ok(attach_res) =
            serde_json::from_value::<nd7_proto::methods::SessionAttachResult>(val)
    {
        rec.lock().await.shadow.last_event_seq = attach_res.current_seq;
    }

    while let Ok(msg) = read_json_frame::<_, ServerMessage>(&mut stream).await {
        if let ServerMessage::Event(ev) = msg {
            let needs_refresh = rec.lock().await.shadow.observe_event(&ev);
            if needs_refresh {
                let _ = refresh_shadow_snapshot(&transport, &rec).await;
            }
        }
    }

    // Event stream ended: if this transport is still the active one, mark reconnecting.
    let should_reconnect = {
        let mut g = rec.lock().await;
        let still_active = g.transport.as_ref().is_some_and(|t| t.is_closed());
        if still_active || g.shadow.state == HostConnectionState::Connected {
            g.shadow.state = HostConnectionState::Reconnecting;
            g.shadow.transport = HostTransportKind::None;
            g.shadow.autoconnect
        } else {
            false
        }
    };
    if should_reconnect {
        hub.trigger_reconnect(&host_name).await;
    }
}

async fn send_and_recv_rpc(stream: &mut BoxedStream, req: &Request) -> io::Result<Response> {
    write_json_frame(stream, req).await?;
    loop {
        let msg: ServerMessage = read_json_frame(stream).await?;
        match msg {
            ServerMessage::Response(resp) if resp.id == req.id => return Ok(resp),
            ServerMessage::Response(_) => continue,
            ServerMessage::Event(_) => continue,
        }
    }
}

async fn write_json_frame<W: AsyncWriteExt + Unpin, T: Serialize>(
    w: &mut W,
    msg: &T,
) -> io::Result<()> {
    let bytes = serde_json::to_vec(msg).map_err(io::Error::other)?;
    if bytes.len() > MAX_CONTROL_FRAME_BYTES {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "control frame exceeds max limit",
        ));
    }
    let header = (bytes.len() as u32).to_be_bytes();
    w.write_all(&header).await?;
    w.write_all(&bytes).await?;
    w.flush().await
}

async fn read_json_frame<R: AsyncReadExt + Unpin, T: DeserializeOwned>(r: &mut R) -> io::Result<T> {
    let mut buf = Vec::new();
    let raw = read_raw_control_frame(r, &mut buf)
        .await?
        .ok_or_else(|| io::Error::new(io::ErrorKind::UnexpectedEof, "EOF reading control frame"))?;
    serde_json::from_slice(&raw).map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))
}

async fn read_raw_control_frame<R: AsyncReadExt + Unpin>(
    r: &mut R,
    buf: &mut Vec<u8>,
) -> io::Result<Option<Vec<u8>>> {
    let mut header = [0u8; 4];
    match r.read_exact(&mut header).await {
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
    buf.resize(len, 0);
    r.read_exact(buf).await?;
    Ok(Some(buf.clone()))
}

/// Proxies a streaming `file.upload` stream (`0x09`/`0x0A`/`0x0B` frames +
/// final JSON response) from a local `owner.sock` client to a remote `aimd`.
pub async fn proxy_remote_file_upload<S>(
    mut local_stream: S,
    host: String,
    mut req: Request,
    hub: Arc<RemoteHub>,
) -> io::Result<()>
where
    S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send + 'static,
{
    let orig_id = req.id;
    req.host = None;
    req.token = None;

    // 1. Open remote stream and forward the initial `file.upload` JSON handshake,
    //    retrying once transparently if a cached transport was stale.
    let mut remote_stream: Option<BoxedStream> = None;
    let mut ready_resp: Option<Response> = None;
    for attempt in 0..2 {
        let mut s = match hub.open_host_stream(&host).await {
            Ok(s) => s,
            Err(err) => {
                let _ = write_json_frame(&mut local_stream, &Response::err(orig_id, err)).await;
                return Ok(());
            }
        };
        match send_and_recv_rpc(&mut s, &req).await {
            Ok(mut resp) => {
                resp.id = orig_id;
                remote_stream = Some(s);
                ready_resp = Some(resp);
                break;
            }
            Err(e) if attempt == 0 => {
                hub.mark_transport_broken(&host, &e.to_string()).await;
                continue;
            }
            Err(e) => {
                hub.mark_transport_broken(&host, &e.to_string()).await;
                let err = RpcError::new(
                    ErrorCode::Internal,
                    format!("remote file.upload to `{host}` failed: {e}"),
                );
                let _ = write_json_frame(&mut local_stream, &Response::err(orig_id, err)).await;
                return Ok(());
            }
        }
    }

    let (mut remote_stream, ready_resp) = match (remote_stream, ready_resp) {
        (Some(s), Some(r)) => (s, r),
        _ => {
            let err = RpcError::new(ErrorCode::Internal, "remote file.upload retry exhausted");
            let _ = write_json_frame(&mut local_stream, &Response::err(orig_id, err)).await;
            return Ok(());
        }
    };

    write_json_frame(&mut local_stream, &ready_resp).await?;
    if ready_resp.error.is_some() {
        return Ok(());
    }

    // 2. Relay binary chunk frames (`0x09`/`0x0A`) from local client -> remote stream
    //    until `0x0B` (`FRAME_FILE_END`).
    let max_wire_chunk = MAX_FILE_CHUNK_BYTES + 16 * 1024;
    let mut chunk_buf = Vec::with_capacity(64 * 1024);
    loop {
        let mut header = [0u8; 4];
        match local_stream.read_exact(&mut header).await {
            Ok(_) => {}
            Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => {
                // Local client cancelled/disconnected; dropping `remote_stream` causes
                // remote `aimd` to clean up its `.part` file automatically.
                return Ok(());
            }
            Err(e) => return Err(e),
        }
        let total_len = u32::from_be_bytes(header) as usize;
        if total_len == 0 || total_len - 1 > max_wire_chunk {
            let err = RpcError::new(
                ErrorCode::InvalidParams,
                format!("invalid upload chunk frame length {total_len}"),
            );
            let _ = write_json_frame(&mut local_stream, &Response::err(orig_id, err)).await;
            return Ok(());
        }
        let payload_len = total_len - 1;
        let mut ft = [0u8; 1];
        local_stream.read_exact(&mut ft).await?;
        let frame_type = ft[0];
        if !matches!(
            frame_type,
            FRAME_FILE_CHUNK | FRAME_FILE_CHUNK_ZSTD | FRAME_FILE_END
        ) {
            let err = RpcError::new(
                ErrorCode::InvalidParams,
                format!("unexpected upload frame type 0x{frame_type:02x}"),
            );
            let _ = write_json_frame(&mut local_stream, &Response::err(orig_id, err)).await;
            return Ok(());
        }

        chunk_buf.resize(payload_len, 0);
        if payload_len > 0 {
            local_stream.read_exact(&mut chunk_buf).await?;
        }

        let wire_hdr = encode_data_header(frame_type, payload_len)?;
        if remote_stream.write_all(&wire_hdr).await.is_err()
            || (!chunk_buf.is_empty() && remote_stream.write_all(&chunk_buf).await.is_err())
        {
            let err = RpcError::new(
                ErrorCode::Internal,
                format!("remote upload stream write failed on `{host}`"),
            );
            let _ = write_json_frame(&mut local_stream, &Response::err(orig_id, err)).await;
            return Ok(());
        }
        if frame_type == FRAME_FILE_END {
            remote_stream.flush().await?;
            break;
        }
    }

    // 3. Read final commit `Response` (`FileUploadCompleteResult`) from remote `aimd`.
    match read_json_frame::<_, Response>(&mut remote_stream).await {
        Ok(mut final_resp) => {
            final_resp.id = orig_id;
            write_json_frame(&mut local_stream, &final_resp).await
        }
        Err(e) => {
            let err = RpcError::new(
                ErrorCode::Internal,
                format!("remote upload commit response failed on `{host}`: {e}"),
            );
            write_json_frame(&mut local_stream, &Response::err(orig_id, err)).await
        }
    }
}

async fn probe_file_upload_support(mut stream: BoxedStream) -> bool {
    let req = Request {
        id: 1,
        method: "help.all".to_owned(),
        params: serde_json::json!({}),
        token: None,
        host: None,
    };
    let Ok(resp) = send_and_recv_rpc(&mut stream, &req).await else {
        return false;
    };
    let Some(val) = resp.result else {
        return false;
    };
    let Ok(help) = serde_json::from_value::<HelpAllResult>(val) else {
        return false;
    };
    help.methods.iter().any(|m| m.name == "file.upload")
}

/// Ensures `path` exists; helper for tests creating isolated `RemoteHub`s.
#[allow(dead_code)]
pub fn hosts_config_in_dir(dir: &Path) -> PathBuf {
    dir.join("hosts.toml")
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU64, Ordering};

    struct TempDirGuard(PathBuf);

    impl TempDirGuard {
        fn new(prefix: &str) -> Self {
            static COUNTER: AtomicU64 = AtomicU64::new(0);
            let n = COUNTER.fetch_add(1, Ordering::Relaxed);
            let dir = std::env::temp_dir().join(format!(
                "aimd-remote-test-{prefix}-{}-{n}",
                std::process::id()
            ));
            let _ = std::fs::remove_dir_all(&dir);
            std::fs::create_dir_all(&dir).expect("create temp test dir");
            Self(dir)
        }
    }

    impl Drop for TempDirGuard {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    #[tokio::test]
    async fn host_remove_hides_discovered_ssh_alias_and_host_add_restores_it() {
        let tmp = TempDirGuard::new("ignored-ssh");
        let ssh_dir = tmp.0.join(".ssh");
        std::fs::create_dir_all(&ssh_dir).expect("create .ssh");
        std::fs::write(
            ssh_dir.join("config"),
            "Host gpu1\n    HostName 10.0.0.1\n\nHost build-box\n    HostName 10.0.0.2\n",
        )
        .expect("write ssh config");

        let config_path = hosts_config_in_dir(&tmp.0);
        let hub = RemoteHub::new_with_config_path(tmp.0.clone(), config_path.clone());

        // Initially both discovered SSH aliases appear in `host_list`.
        let initial_names: Vec<String> = hub
            .host_list()
            .await
            .hosts
            .into_iter()
            .map(|h| h.name)
            .collect();
        assert_eq!(initial_names, vec!["build-box".to_owned(), "gpu1".to_owned()]);

        // Removing a discovered SSH alias hides it via `ignored_ssh_hosts` and returns removed=true.
        let remove_res = hub
            .host_remove(HostRemoveParams {
                name: "gpu1".to_owned(),
            })
            .await
            .expect("host_remove gpu1");
        assert!(remove_res.removed);
        assert_eq!(remove_res.name, "gpu1");

        let cfg = load_hosts_config(&config_path).expect("load hosts.toml");
        assert!(cfg.ignored_ssh_hosts.contains("gpu1"));
        assert!(!cfg.hosts.contains_key("gpu1"));

        // `host_list` now omits the hidden alias.
        let after_hide: Vec<String> = hub
            .host_list()
            .await
            .hosts
            .into_iter()
            .map(|h| h.name)
            .collect();
        assert_eq!(after_hide, vec!["build-box".to_owned()]);

        // Re-adding the alias via `host_add` removes it from `ignored_ssh_hosts` and restores it.
        let added = hub
            .host_add(HostAddParams {
                name: "gpu1".to_owned(),
                ssh_target: "ubuntu@gpu1".to_owned(),
                autoconnect: true,
                quic_port: Some(4433),
                quic_host: Some("100.64.0.1".to_owned()),
                tags: vec!["gpu".to_owned()],
            })
            .await
            .expect("host_add gpu1");
        assert_eq!(added.name, "gpu1");
        assert_eq!(added.ssh_target, "ubuntu@gpu1");
        assert!(added.autoconnect);
        assert!(!added.ad_hoc);

        let cfg_after_add = load_hosts_config(&config_path).expect("load hosts.toml after add");
        assert!(!cfg_after_add.ignored_ssh_hosts.contains("gpu1"));
        assert!(cfg_after_add.hosts.contains_key("gpu1"));

        let after_restore: Vec<String> = hub
            .host_list()
            .await
            .hosts
            .into_iter()
            .map(|h| h.name)
            .collect();
        assert_eq!(after_restore, vec!["build-box".to_owned(), "gpu1".to_owned()]);
    }

    #[tokio::test]
    async fn host_add_and_remove_fail_closed_on_malformed_hosts_toml() {
        let tmp = TempDirGuard::new("malformed-toml");
        let config_path = hosts_config_in_dir(&tmp.0);
        let broken = "ignored_ssh_hosts = [unterminated\n[hosts.keep]\nssh_target = \"keep\"\n";
        std::fs::write(&config_path, broken).expect("write malformed hosts.toml");

        let hub = RemoteHub::new_with_config_path(tmp.0.clone(), config_path.clone());

        let add_err = hub
            .host_add(HostAddParams {
                name: "gpu1".to_owned(),
                ssh_target: "ubuntu@gpu1".to_owned(),
                autoconnect: false,
                quic_port: None,
                quic_host: None,
                tags: vec![],
            })
            .await
            .expect_err("host_add must fail on malformed hosts.toml");
        assert_eq!(add_err.code, ErrorCode::Internal);
        assert!(add_err.message.contains("failed reading hosts.toml"));
        assert_eq!(
            std::fs::read_to_string(&config_path).expect("read after failed add"),
            broken
        );

        let remove_err = hub
            .host_remove(HostRemoveParams {
                name: "keep".to_owned(),
            })
            .await
            .expect_err("host_remove must fail on malformed hosts.toml");
        assert_eq!(remove_err.code, ErrorCode::Internal);
        assert!(remove_err.message.contains("failed reading hosts.toml"));
        assert_eq!(
            std::fs::read_to_string(&config_path).expect("read after failed remove"),
            broken
        );
    }

    #[tokio::test]
    async fn concurrent_host_add_serializes_without_losing_entries() {
        let tmp = TempDirGuard::new("concurrent-add");
        let config_path = hosts_config_in_dir(&tmp.0);
        let hub = RemoteHub::new_with_config_path(tmp.0.clone(), config_path.clone());

        let mut joins = Vec::new();
        for i in 0..12 {
            let hub_c = Arc::clone(&hub);
            joins.push(tokio::spawn(async move {
                hub_c
                    .host_add(HostAddParams {
                        name: format!("host-{i:02}"),
                        ssh_target: format!("user@host-{i:02}"),
                        autoconnect: false,
                        quic_port: Some(4400 + i as u16),
                        quic_host: Some(format!("100.64.0.{}", i + 1)),
                        tags: vec![],
                    })
                    .await
            }));
        }
        for j in joins {
            j.await.expect("join").expect("host_add ok");
        }

        let cfg = load_hosts_config(&config_path).expect("load final hosts.toml");
        assert_eq!(cfg.hosts.len(), 12);
        for i in 0..12 {
            assert!(cfg.hosts.contains_key(&format!("host-{i:02}")));
        }
    }

    #[tokio::test]
    async fn host_add_clears_resume_cred_and_udp_hint_only_when_target_changes() {
        let tmp = TempDirGuard::new("target-change");
        let config_path = hosts_config_in_dir(&tmp.0);
        let hub = RemoteHub::new_with_config_path(tmp.0.clone(), config_path);

        hub.host_add(HostAddParams {
            name: "gpu1".to_owned(),
            ssh_target: "ubuntu@gpu1".to_owned(),
            autoconnect: false,
            quic_port: Some(4433),
            quic_host: Some("100.64.0.1".to_owned()),
            tags: vec!["a".to_owned()],
        })
        .await
        .expect("initial add");

        let dummy_cred = CachedResumeCredential {
            remote_addr: "100.64.0.1:4433".parse().unwrap(),
            cert_sha256: "0".repeat(64),
            resume_token: "dGVzdA==".to_owned(),
            expires_at: Instant::now() + Duration::from_secs(3600),
        };

        let rec = hub.hosts.read().await.get("gpu1").cloned().expect("rec");
        {
            let mut g = rec.lock().await;
            g.resume_cred = Some(dummy_cred.clone());
            g.udp_blocked_hint = true;
        }

        // Updating metadata only (autoconnect/tags) preserves cached resume_cred & udp_blocked_hint.
        hub.host_add(HostAddParams {
            name: "gpu1".to_owned(),
            ssh_target: "ubuntu@gpu1".to_owned(),
            autoconnect: true,
            quic_port: Some(4433),
            quic_host: Some("100.64.0.1".to_owned()),
            tags: vec!["b".to_owned()],
        })
        .await
        .expect("metadata-only update");
        {
            let g = rec.lock().await;
            assert!(g.resume_cred.is_some());
            assert!(g.udp_blocked_hint);
        }

        // Changing quic_host clears both resume_cred and udp_blocked_hint.
        hub.host_add(HostAddParams {
            name: "gpu1".to_owned(),
            ssh_target: "ubuntu@gpu1".to_owned(),
            autoconnect: true,
            quic_port: Some(4433),
            quic_host: Some("100.64.0.2".to_owned()),
            tags: vec!["b".to_owned()],
        })
        .await
        .expect("quic_host change");
        {
            let g = rec.lock().await;
            assert!(g.resume_cred.is_none());
            assert!(!g.udp_blocked_hint);
        }

        // Re-populate and verify quic_port change also clears both.
        {
            let mut g = rec.lock().await;
            g.resume_cred = Some(dummy_cred.clone());
            g.udp_blocked_hint = true;
        }
        hub.host_add(HostAddParams {
            name: "gpu1".to_owned(),
            ssh_target: "ubuntu@gpu1".to_owned(),
            autoconnect: true,
            quic_port: Some(4444),
            quic_host: Some("100.64.0.2".to_owned()),
            tags: vec!["b".to_owned()],
        })
        .await
        .expect("quic_port change");
        {
            let g = rec.lock().await;
            assert!(g.resume_cred.is_none());
            assert!(!g.udp_blocked_hint);
        }

        // Re-populate and verify ssh_target change also clears both.
        {
            let mut g = rec.lock().await;
            g.resume_cred = Some(dummy_cred);
            g.udp_blocked_hint = true;
        }
        hub.host_add(HostAddParams {
            name: "gpu1".to_owned(),
            ssh_target: "ubuntu@gpu1-new".to_owned(),
            autoconnect: true,
            quic_port: Some(4444),
            quic_host: Some("100.64.0.2".to_owned()),
            tags: vec!["b".to_owned()],
        })
        .await
        .expect("ssh_target change");
        {
            let g = rec.lock().await;
            assert!(g.resume_cred.is_none());
            assert!(!g.udp_blocked_hint);
        }
    }

    #[tokio::test]
    async fn host_add_rejects_invalid_quic_host() {
        let tmp = TempDirGuard::new("invalid-quic-host");
        let config_path = hosts_config_in_dir(&tmp.0);
        let hub = RemoteHub::new_with_config_path(tmp.0.clone(), config_path);

        for bad in ["gpu1:4433", "https://gpu1", "gpu1/path", "", "   ", "[::1]:4433"] {
            let err = hub
                .host_add(HostAddParams {
                    name: "gpu1".to_owned(),
                    ssh_target: "ubuntu@gpu1".to_owned(),
                    autoconnect: false,
                    quic_port: None,
                    quic_host: Some(bad.to_owned()),
                    tags: vec![],
                })
                .await
                .expect_err("invalid quic_host must fail");
            assert_eq!(err.code, ErrorCode::InvalidParams);
        }
    }
}
