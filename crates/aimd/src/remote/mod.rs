//! Aim Roam Edge Hub (`RemoteHub`): persistent multi-machine connection pool,
//! Fleet Shadow Cache, Smart Happy Eyeballs (QUIC roaming + `yamux` SSH-stdio
//! fallback), transparent data-stream splicing, and sleep/wake probing.

pub mod bootstrap;
pub mod deploy;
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
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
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
        HostUpgradeParams, HostUpgradeResult, RemoteIssueTicketResult, ServerVersionResult,
        SessionAttachParams, SessionListResult, SessionViewParams,
    },
};
use rand_core::OsRng;
use serde::{Serialize, de::DeserializeOwned};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    sync::{Mutex, RwLock},
};

use self::{
    bootstrap::{resolve_udp_candidates_async, run_ssh_bootstrap},
    quic::CachedResumeCredential,
    shadow::{ShadowHostState, now_epoch_ms},
    ssh_config::{
        HostConfigEntry, default_hosts_config_path, discover_ssh_config_hosts, load_hosts_config,
        normalize_request_host, resolve_ssh_config_async, save_hosts_config, validate_host_alias,
        validate_quic_host, validate_ssh_target, with_hosts_config_lock,
    },
    ssh_mux::SshMuxTransport,
    transport::{
        BoxedStream, RemoteTransport, connect_smart, race_quic_bootstrap,
        spawn_network_wake_watcher,
    },
};

const AD_HOC_IDLE_REAP: Duration = Duration::from_secs(30 * 60);
const MAX_SKIPPED_RPC_FRAMES: usize = 256;
const REMOTE_RPC_TIMEOUT: Duration = Duration::from_secs(30);
const SHADOW_REFRESH_TIMEOUT: Duration = Duration::from_secs(10);
const PROBE_TIMEOUT: Duration = Duration::from_secs(5);
const MAX_FRAME_INITIAL_RESERVE: usize = 64 * 1024;

/// RAII guard tracking an active long-lived stream (`data.attach`, `session.attach`,
/// or `file.upload`) so idle reaping never tears down a host with open panes/streams.
pub struct ActiveStreamGuard(Arc<AtomicUsize>);

impl Drop for ActiveStreamGuard {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::AcqRel);
    }
}

/// Returns `true` for read-only / idempotent RPC methods that may safely be retried
/// after writing to a remote stream if the transport drops before a reply arrives.
pub fn is_idempotent_rpc_method(method: &str) -> bool {
    matches!(
        method,
        "server.version"
            | "help.all"
            | "help.method"
            | "session.list"
            | "session.view"
            | "block.get"
            | "block.capture"
            | "block.list"
            | "window.list"
            | "window.get"
            | "host.list"
            | "host.sessions"
            | "host.doctor"
    )
}

struct HostRecord {
    shadow: ShadowHostState,
    transport: Option<RemoteTransport>,
    resume_cred: Option<CachedResumeCredential>,
    udp_blocked_hint: bool,
    last_activity: Instant,
    generation: u64,
    connect_lock: Arc<Mutex<()>>,
    active_streams: Arc<AtomicUsize>,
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
            generation: 0,
            connect_lock: Arc::new(Mutex::new(())),
            active_streams: Arc::new(AtomicUsize::new(0)),
            event_task: None,
            reconnect_task: None,
        }
    }

    fn bump_generation(&mut self) -> u64 {
        self.generation = self.generation.wrapping_add(1);
        self.generation
    }

    fn has_active_reconnect(&self) -> bool {
        self.reconnect_task
            .as_ref()
            .is_some_and(|h| !h.is_finished())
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
    reaper_task: Mutex<Option<tokio::task::JoinHandle<()>>>,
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
            reaper_task: Mutex::new(None),
        })
    }

    /// Starts background sleep/wake + network-interface monitoring and triggers
    /// autoconnect for hosts with `autoconnect = true`.
    pub fn start_background_tasks(self: &Arc<Self>) {
        let hub_wake = Arc::downgrade(self);
        let wake_handle = spawn_network_wake_watcher(move |_reason| {
            if let Some(hub) = hub_wake.upgrade() {
                tokio::spawn(async move {
                    hub.handle_network_or_wake_event().await;
                });
            }
        });
        if let Ok(mut guard) = self.wake_task.try_lock()
            && let Some(old) = guard.replace(wake_handle)
        {
            old.abort();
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

        // Periodic idle reaper for ad-hoc hosts with 0 active streams and 0 recent activity.
        let weak_reap = Arc::downgrade(self);
        let reaper_handle = tokio::spawn(async move {
            loop {
                tokio::time::sleep(Duration::from_secs(60)).await;
                let Some(hub_reap) = weak_reap.upgrade() else {
                    break;
                };
                hub_reap.reap_idle_ad_hoc().await;
            }
        });
        if let Ok(mut guard) = self.reaper_task.try_lock()
            && let Some(old) = guard.replace(reaper_handle)
        {
            old.abort();
        }
    }

    /// Stops all remote transports and background tasks cleanly on daemon shutdown.
    pub async fn shutdown(&self) {
        if let Some(h) = self.wake_task.lock().await.take() {
            h.abort();
        }
        if let Some(h) = self.reaper_task.lock().await.take() {
            h.abort();
        }
        let recs: Vec<Arc<Mutex<HostRecord>>> = self.hosts.read().await.values().cloned().collect();
        for rec in recs {
            let mut g = rec.lock().await;
            g.bump_generation();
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

    /// Acquires an RAII guard marking an active stream on `raw_host`, preventing
    /// the ad-hoc idle reaper from tearing down the host while the stream is open.
    pub async fn acquire_active_stream_guard(&self, raw_host: &str) -> Option<ActiveStreamGuard> {
        let key = normalize_request_host(raw_host).unwrap_or_else(|_| raw_host.to_owned());
        let rec = self.hosts.read().await.get(&key).cloned()?;
        let counter = {
            let mut g = rec.lock().await;
            g.last_activity = Instant::now();
            Arc::clone(&g.active_streams)
        };
        counter.fetch_add(1, Ordering::AcqRel);
        Some(ActiveStreamGuard(counter))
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
        self.attach_direct_transport_with_mode(name, transport, resume_cred, false)
            .await
    }

    /// Like [`Self::attach_direct_transport`], allowing tests to mark the host record
    /// as `ad_hoc` (for idle-reaper testing).
    pub async fn attach_direct_transport_with_mode(
        self: &Arc<Self>,
        name: &str,
        transport: RemoteTransport,
        resume_cred: Option<CachedResumeCredential>,
        ad_hoc: bool,
    ) -> Result<HostStatusView, RpcError> {
        let rec = self.ensure_host_record(name, ad_hoc).await?;
        let canonical = rec.lock().await.shadow.name.clone();
        self.install_connected_transport(
            &rec,
            &canonical,
            transport,
            resume_cred,
            None,
            None,
            None,
        )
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
            g.bump_generation();
            t.close().await;
            g.shadow.state = if g.has_active_reconnect() {
                HostConnectionState::Reconnecting
            } else {
                HostConnectionState::Disconnected
            };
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
                        g.shadow.state = if g.has_active_reconnect() {
                            HostConnectionState::Reconnecting
                        } else {
                            HostConnectionState::Disconnected
                        };
                    }
                }
                out_map.insert(name.clone(), g.shadow.to_status_view());
            }
        }
        let config_path = self.config_path.clone();
        let home = self.home.clone();
        let (ignored_ssh_hosts, discovered_aliases) = tokio::task::spawn_blocking(move || {
            let ignored = load_hosts_config(&config_path)
                .map(|c| c.ignored_ssh_hosts)
                .unwrap_or_default();
            let discovered = discover_ssh_config_hosts(&home);
            (ignored, discovered)
        })
        .await
        .unwrap_or_default();
        // Merge read-only `~/.ssh/config` discovered aliases not yet in `hosts.toml`
        // and not explicitly hidden by the user.
        for alias in discovered_aliases {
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
                validate_quic_host(raw).map_err(|e| RpcError::new(ErrorCode::InvalidParams, e))?,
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
                save_hosts_config(&config_path, &cfg)
                    .map_err(|e| io::Error::new(e.kind(), format!("failed saving hosts.toml: {e}")))
            })
        })
        .await
        .map_err(|e| RpcError::new(ErrorCode::Internal, format!("hosts.toml task failed: {e}")))?
        .map_err(|e| RpcError::new(ErrorCode::Internal, e.to_string()))?;

        let rec = {
            let mut map = self.hosts.write().await;
            if let Some(existing) = map.get(&name).cloned() {
                let mut g = existing.lock().await;
                let target_changed = g.shadow.ssh_target != ssh_target
                    || g.shadow.quic_host != quic_host
                    || g.shadow.quic_port != params.quic_port;
                if target_changed {
                    g.bump_generation();
                    if let Some(h) = g.event_task.take() {
                        h.abort();
                    }
                    if let Some(h) = g.reconnect_task.take() {
                        h.abort();
                    }
                    if let Some(t) = g.transport.take() {
                        t.close().await;
                    }
                    g.resume_cred = None;
                    g.udp_blocked_hint = false;
                    g.shadow.state = HostConnectionState::Disconnected;
                    g.shadow.transport = HostTransportKind::None;
                    g.shadow.rtt_ms = None;
                    g.shadow.last_error = None;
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
                let added_ignored = is_discovered_ssh && cfg.ignored_ssh_hosts.insert(name_for_cfg);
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
            g.bump_generation();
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
        let connect_lock = rec.lock().await.connect_lock.clone();
        let _flight = connect_lock.lock().await;
        self.connect_host_locked(&rec).await
    }

    async fn connect_host_locked(
        self: &Arc<Self>,
        rec: &Arc<Mutex<HostRecord>>,
    ) -> Result<HostStatusView, RpcError> {
        let (name, ssh_target, quic_port, quic_host, cached_resume, udp_blocked, start_gen) = {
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
                g.generation,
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
                if g.generation == start_gen {
                    let lower = err_msg.to_ascii_lowercase();
                    let is_permanent_auth_failure = !lower.contains("timed out")
                        && (lower.contains("permission denied")
                            || lower.contains("authentication failed")
                            || lower.contains("publickey")
                            || lower.contains("host key verification failed")
                            || lower.contains("quic auth rejected")
                            || lower.contains("auth rejected")
                            || lower.contains("invalid token")
                            || lower.contains("unauthorized"));
                    g.shadow.state = if is_permanent_auth_failure {
                        HostConnectionState::AuthFailed
                    } else {
                        HostConnectionState::Disconnected
                    };
                    g.shadow.last_error = Some(err_msg.clone());
                }
                return Err(RpcError::new(ErrorCode::Internal, err_msg));
            }
        };

        let installed = self
            .install_connected_transport(
                rec,
                &name,
                outcome.transport,
                outcome.resume_cred,
                Some(start_gen),
                Some(outcome.udp_blocked),
                outcome.bootstrap_info,
            )
            .await;
        if !installed {
            return Err(RpcError::new(
                ErrorCode::NotFound,
                format!("host `{name}` was removed or reconfigured while connecting"),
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
        g.bump_generation();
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
        let (transport, probe_gen) = {
            let mut g = rec.lock().await;
            g.udp_blocked_hint = false;
            (g.transport.clone(), g.generation)
        };
        if let Some(t) = transport {
            if t.probe_or_migrate().await.is_ok() {
                let mut g = rec.lock().await;
                if g.generation == probe_gen {
                    if let Some(rtt) = t.rtt_ms() {
                        g.shadow.rtt_ms = Some(rtt);
                    }
                    g.shadow.last_seen_ms = Some(now_epoch_ms());
                }
                return Ok(g.shadow.to_status_view());
            }
            let mut g = rec.lock().await;
            if g.generation == probe_gen {
                g.bump_generation();
                if let Some(old) = g.transport.take() {
                    old.close().await;
                }
                g.shadow.state = HostConnectionState::Disconnected;
                g.shadow.transport = HostTransportKind::None;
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
        let resolved = resolve_ssh_config_async(&ssh_target).await;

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

                let local_ver = env!("CARGO_PKG_VERSION");
                let outdated = deploy::is_version_newer(local_ver, &ticket.server_version);
                checks.push(HostDoctorCheck {
                    name: "version_parity".into(),
                    ok: !outdated,
                    detail: if outdated {
                        format!(
                            "remote aimd {} is behind local aimd {local_ver}",
                            ticket.server_version
                        )
                    } else {
                        format!(
                            "remote aimd {} is up to date with local aimd {local_ver}",
                            ticket.server_version
                        )
                    },
                    hint: outdated.then(|| {
                        format!(
                            "Run `aim host upgrade {name}` to update remote aimd to {local_ver}"
                        )
                    }),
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

                let candidates =
                    resolve_udp_candidates_async(&resolved, quic_host.as_deref(), &ticket).await;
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
                    hint: Some(format!(
                        "Verify `ssh {name}` works non-interactively, or run `aim host install {name}` to deploy aimd over SSH"
                    )),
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

    /// Installs or upgrades `aimd` and `aim` on a remote Linux or macOS host over
    /// hardened SSH, verifying SHA-256 checksums locally before streaming the archive
    /// over SSH stdin, then gracefully restarting and reconnecting `aimd`.
    pub async fn host_upgrade(
        self: &Arc<Self>,
        params: &HostUpgradeParams,
    ) -> Result<HostUpgradeResult, RpcError> {
        let rec = self.ensure_host_record(&params.host, true).await?;
        let (name, ssh_target) = {
            let g = rec.lock().await;
            (g.shadow.name.clone(), g.shadow.ssh_target.clone())
        };

        let probe = deploy::probe_remote_platform(&ssh_target)
            .await
            .map_err(|e| RpcError::new(ErrorCode::Internal, e))?;

        let target_version = deploy::resolve_target_version(params.version.as_deref())
            .await
            .map_err(|e| RpcError::new(ErrorCode::InvalidParams, e))?;

        let archive_bytes = deploy::fetch_verified_archive(
            &probe.os,
            &probe.arch,
            &target_version,
            params.archive_path.as_deref(),
        )
        .await
        .map_err(|e| RpcError::new(ErrorCode::Internal, e))?;

        let installed = deploy::stream_install_archive(&ssh_target, &probe.os, &archive_bytes)
            .await
            .map_err(|e| RpcError::new(ErrorCode::Internal, e))?;

        let installed_version = installed
            .installed_version
            .unwrap_or_else(|| target_version.clone());

        let mut restarted = false;
        let mut reconnected = false;
        let (linger_enabled, status) = if !params.no_restart {
            let had_active_transport = {
                let g = rec.lock().await;
                g.transport.is_some()
            };
            if probe.previous_version.is_some() || had_active_transport {
                let _ = deploy::stop_remote_aimd_gracefully(&ssh_target).await;
                // Tear down cached transport and stale QUIC resume credential because the
                // restarted remote `aimd` mints a fresh ephemeral Ed25519 certificate.
                {
                    let mut g = rec.lock().await;
                    g.bump_generation();
                    if let Some(h) = g.event_task.take() {
                        h.abort();
                    }
                    if let Some(h) = g.reconnect_task.take() {
                        h.abort();
                    }
                    if let Some(t) = g.transport.take() {
                        t.close().await;
                    }
                    g.resume_cred = None;
                    g.shadow.state = HostConnectionState::Disconnected;
                    g.shadow.transport = HostTransportKind::None;
                }
                restarted = true;
            }

            match self.connect_host(&name).await {
                Ok(view) => {
                    reconnected = true;
                    (view.linger_enabled, Some(view))
                }
                Err(_) => {
                    let view = rec.lock().await.shadow.to_status_view();
                    (view.linger_enabled, Some(view))
                }
            }
        } else {
            let mut g = rec.lock().await;
            g.shadow.os = Some(probe.os.clone());
            g.shadow.arch = Some(probe.arch.clone());
            let view = g.shadow.to_status_view();
            (view.linger_enabled, Some(view))
        };

        Ok(HostUpgradeResult {
            host: name,
            ssh_target,
            os: probe.os,
            arch: probe.arch,
            previous_version: probe.previous_version,
            installed_version,
            install_path: installed.install_path,
            restarted,
            reconnected,
            linger_enabled,
            status,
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
    /// Tier-2 Zero-SSH QUIC Resume / full reconnect if the transport dropped),
    /// returning `(stream, transport_generation)` so callers can gate reconnect
    /// and broken-transport notifications against stale generations.
    pub async fn open_host_stream(
        self: &Arc<Self>,
        raw_host: &str,
    ) -> Result<(BoxedStream, u64), RpcError> {
        let rec = self.ensure_host_record(raw_host, true).await?;
        let (existing, existing_gen) = {
            let mut g = rec.lock().await;
            g.last_activity = Instant::now();
            (g.transport.clone(), g.generation)
        };

        if let Some(t) = existing
            && !t.is_closed()
            && let Ok(stream) = t.open_stream().await
        {
            return Ok((stream, existing_gen));
        }

        // Single-flight connect lock across Tier-2 resume and full connect so
        // concurrent splicers/RPCs reuse the winning transport instead of racing
        // and invalidating rotating resume tokens.
        let connect_lock = rec.lock().await.connect_lock.clone();
        let _flight = connect_lock.lock().await;

        // Re-check whether another caller already reconnected while we waited.
        let (name, cached_resume, start_gen, existing_after_lock) = {
            let mut g = rec.lock().await;
            g.last_activity = Instant::now();
            (
                g.shadow.name.clone(),
                g.resume_cred.clone(),
                g.generation,
                g.transport.clone(),
            )
        };
        if let Some(t) = existing_after_lock
            && !t.is_closed()
            && let Ok(stream) = t.open_stream().await
        {
            return Ok((stream, start_gen));
        }

        // Attempt fast Tier-2 Zero-SSH QUIC Resume if we hold a cached credential!
        if let Some(cred) = cached_resume
            && let Ok((quic, rotated)) = self::quic::QuicTransport::connect_resume(
                &cred,
                &self.client_key,
                transport::TIER2_RESUME_TIMEOUT,
            )
            .await
        {
            let t = RemoteTransport::Quic(quic);
            let installed = self
                .install_connected_transport(
                    &rec,
                    &name,
                    t.clone(),
                    Some(rotated),
                    Some(start_gen),
                    None,
                    None,
                )
                .await;
            if !installed {
                return Err(RpcError::new(
                    ErrorCode::NotFound,
                    format!("host `{name}` was removed or reconfigured during resume"),
                ));
            }
            let installed_gen = rec.lock().await.generation;
            if let Ok(stream) = t.open_stream().await {
                return Ok((stream, installed_gen));
            }
        }

        // Full smart connect (SSH bootstrap -> Happy Eyeballs QUIC vs SSH-Mux)
        // while holding `_flight` so we remain strictly single-flight.
        self.connect_host_locked(&rec).await?;
        let (t, cur_gen) = {
            let g = rec.lock().await;
            let t = g.transport.clone().ok_or_else(|| {
                RpcError::new(
                    ErrorCode::Internal,
                    format!("host `{raw_host}` disconnected"),
                )
            })?;
            (t, g.generation)
        };
        let stream = t.open_stream().await.map_err(|e| {
            RpcError::new(
                ErrorCode::Internal,
                format!("remote stream open failed: {e}"),
            )
        })?;
        Ok((stream, cur_gen))
    }

    /// Forwards a single JSON-RPC `Request` to `raw_host`, stripping `host`/`token`
    /// on the remote wire (remote `aimd` runs as authenticated `Principal::Owner`).
    pub async fn forward_rpc(self: &Arc<Self>, raw_host: &str, mut req: Request) -> Response {
        let orig_id = req.id;
        req.host = None;
        req.token = None;

        // Only idempotent/read-only methods may be retried after writing to the
        // remote stream; non-idempotent mutations (`session.create`, `block.input`,
        // `server.stop`, etc.) are NEVER re-executed after write.
        let max_attempts = if is_idempotent_rpc_method(&req.method) {
            2
        } else {
            1
        };
        for attempt in 0..max_attempts {
            let (mut stream, stream_gen) = match self.open_host_stream(raw_host).await {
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
                                | "session.reorder"
                                | "session.new_window"
                                | "session.new_split"
                                | "session.close_window"
                                | "window.set_label"
                                | "window.move"
                                | "block.set_label"
                                | "block.close"
                        )
                    {
                        let key = normalize_request_host(raw_host)
                            .unwrap_or_else(|_| raw_host.to_owned());
                        if let Some(rec) = self.hosts.read().await.get(&key).cloned() {
                            let (transport, cur_gen) = {
                                let g = rec.lock().await;
                                (g.transport.clone(), g.generation)
                            };
                            if let Some(t) = transport {
                                let _ = refresh_shadow_snapshot(&t, &rec, cur_gen).await;
                            }
                        }
                    }
                    return resp;
                }
                Err(e) if attempt + 1 < max_attempts && e.kind() != io::ErrorKind::TimedOut => {
                    // Stale connection on a read-only/idempotent RPC; drop only if
                    // this generation is still current and retry once.
                    self.mark_transport_broken(raw_host, stream_gen, &e.to_string())
                        .await;
                    continue;
                }
                Err(e) => {
                    if e.kind() != io::ErrorKind::TimedOut {
                        self.mark_transport_broken(raw_host, stream_gen, &e.to_string())
                            .await;
                    }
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

    /// Proxies a `session.attach` subscription to `raw_host`, writing the initial
    /// `Response` ack onto `out_tx` BEFORE spawning the event-forwarding loop so
    /// events can never overtake the ack and error responses never spawn a task.
    pub async fn forward_session_attach(
        self: &Arc<Self>,
        raw_host: &str,
        req_id: u64,
        params: SessionAttachParams,
        out_tx: tokio::sync::mpsc::Sender<Vec<u8>>,
    ) -> Result<Option<tokio::task::JoinHandle<()>>, RpcError> {
        let (mut stream, stream_gen) = self.open_host_stream(raw_host).await?;
        let active_guard = self.acquire_active_stream_guard(raw_host).await;
        let remote_req = Request {
            id: req_id,
            method: "session.attach".to_owned(),
            params: serde_json::to_value(params)
                .map_err(|e| RpcError::new(ErrorCode::Internal, e.to_string()))?,
            token: None,
            host: None,
        };
        match tokio::time::timeout(
            REMOTE_RPC_TIMEOUT,
            write_json_frame(&mut stream, &remote_req),
        )
        .await
        {
            Ok(Ok(())) => {}
            Ok(Err(e)) => {
                self.mark_transport_broken(raw_host, stream_gen, &e.to_string())
                    .await;
                return Err(RpcError::new(
                    ErrorCode::Internal,
                    format!("remote attach write failed: {e}"),
                ));
            }
            Err(_) => {
                return Err(RpcError::new(
                    ErrorCode::Internal,
                    "remote attach write timed out",
                ));
            }
        }

        let first_msg: ServerMessage =
            match tokio::time::timeout(REMOTE_RPC_TIMEOUT, read_json_frame(&mut stream)).await {
                Ok(Ok(msg)) => msg,
                Ok(Err(e)) => {
                    self.mark_transport_broken(raw_host, stream_gen, &e.to_string())
                        .await;
                    return Err(RpcError::new(
                        ErrorCode::Internal,
                        format!("remote attach read failed: {e}"),
                    ));
                }
                Err(_) => {
                    return Err(RpcError::new(
                        ErrorCode::Internal,
                        "remote attach read timed out",
                    ));
                }
            };
        let mut resp = match first_msg {
            ServerMessage::Response(r) => r,
            ServerMessage::Event(_) => {
                return Err(RpcError::new(
                    ErrorCode::Internal,
                    "unexpected event before session.attach ack",
                ));
            }
        };
        resp.id = req_id;

        let ack_bytes = serde_json::to_vec(&resp).map_err(|e| {
            RpcError::new(ErrorCode::Internal, format!("serialize ack failed: {e}"))
        })?;
        if out_tx.send(ack_bytes).await.is_err() {
            return Ok(None);
        }

        if resp.error.is_some() {
            // Remote rejected `session.attach`: drop `stream` without spawning a task.
            return Ok(None);
        }

        let task = tokio::spawn(async move {
            let _active_guard = active_guard;
            let mut buf = Vec::with_capacity(4096);
            while let Ok(Some(raw)) = read_raw_control_frame(&mut stream, &mut buf).await {
                if out_tx.send(raw).await.is_err() {
                    break;
                }
            }
        });
        Ok(Some(task))
    }

    pub fn trigger_reconnect<'a>(
        self: &'a Arc<Self>,
        raw_host: &'a str,
        failed_gen: Option<u64>,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send + 'a>> {
        Box::pin(async move {
            let key = normalize_request_host(raw_host).unwrap_or_else(|_| raw_host.to_owned());
            let rec = self.hosts.read().await.get(&key).cloned();
            let Some(rec) = rec else {
                return;
            };
            let mut g = rec.lock().await;
            // Ignore stale disconnect notifications from an older transport generation
            // so N concurrent splicers dropping an old link cannot tear down the newly
            // recovered transport.
            if failed_gen.is_some_and(|fg| g.generation != fg) {
                return;
            }
            g.bump_generation();
            if let Some(t) = g.transport.take() {
                t.close().await;
            }
            g.shadow.state = HostConnectionState::Reconnecting;
            g.shadow.transport = HostTransportKind::None;
            if g.has_active_reconnect() {
                return;
            }
            let hub = Arc::clone(self);
            let rec_c = Arc::clone(&rec);
            let host_name = g.shadow.name.clone();
            g.reconnect_task = Some(tokio::spawn(async move {
                let mut delay_ms = 250u64;
                let mut attempt = 0u32;
                loop {
                    tokio::time::sleep(Duration::from_millis(delay_ms)).await;
                    attempt = attempt.saturating_add(1);

                    // Stop cleanly if the host was removed, manually disconnected, or
                    // already reconnected by another caller.
                    if !hub.is_record_current(&host_name, &rec_c).await {
                        return;
                    }
                    let (already_connected, is_autoconnect) = {
                        let g = rec_c.lock().await;
                        let connected = g.transport.as_ref().is_some_and(|t| !t.is_closed());
                        (connected, g.shadow.autoconnect)
                    };
                    if already_connected {
                        return;
                    }

                    if hub.connect_host(&host_name).await.is_ok() {
                        return;
                    }

                    // Stop retrying on permanent SSH authentication failure instead of
                    // hammering the server every 30s until user fixes credentials.
                    {
                        let g = rec_c.lock().await;
                        if g.shadow.state == HostConnectionState::AuthFailed {
                            return;
                        }
                    }

                    // Non-autoconnect hosts stop after 5 bounded attempts and transition
                    // cleanly to `Disconnected` (never stuck in `Reconnecting`).
                    if !is_autoconnect && attempt >= 5 {
                        let mut g = rec_c.lock().await;
                        if g.transport.as_ref().is_none_or(|t| t.is_closed())
                            && g.shadow.state == HostConnectionState::Reconnecting
                        {
                            g.shadow.state = HostConnectionState::Disconnected;
                            g.shadow.transport = HostTransportKind::None;
                        }
                        return;
                    }

                    // Keep reporting `Reconnecting` while actively retrying
                    // (preserving `AuthFailed` if authentication failed).
                    {
                        let mut g = rec_c.lock().await;
                        if g.transport.as_ref().is_none_or(|t| t.is_closed())
                            && g.shadow.state == HostConnectionState::Disconnected
                        {
                            g.shadow.state = HostConnectionState::Reconnecting;
                        }
                    }

                    delay_ms = (delay_ms.saturating_mul(2)).min(30_000);
                }
            }));
        })
    }

    // ========================================================================
    // Internal lifecycle & Shadow Cache sync
    // ========================================================================

    async fn is_record_current(&self, name: &str, rec: &Arc<Mutex<HostRecord>>) -> bool {
        self.hosts
            .read()
            .await
            .get(name)
            .is_some_and(|cur| Arc::ptr_eq(cur, rec))
    }

    /// Atomically installs `transport` (plus optional `udp_blocked_hint` and
    /// `bootstrap_info`) on `rec` iff `rec` is still the current entry in
    /// `self.hosts` AND `expected_gen` (when supplied) still matches `rec.generation`.
    /// Returns `true` if installed and still current, or `false` (closing `transport`)
    /// if aborted due to concurrent removal, disconnect, or target reconfiguration.
    #[allow(clippy::too_many_arguments)]
    async fn install_connected_transport(
        self: &Arc<Self>,
        rec: &Arc<Mutex<HostRecord>>,
        host_name: &str,
        transport: RemoteTransport,
        resume_cred: Option<CachedResumeCredential>,
        expected_gen: Option<u64>,
        udp_blocked_hint: Option<bool>,
        bootstrap_info: Option<RemoteIssueTicketResult>,
    ) -> bool {
        let kind = transport.kind();
        let rtt = transport.rtt_ms();
        let cur_task = tokio::task::try_id();
        let installed_gen = {
            // Lock order strictly matches `host_add` / `host_sessions`: `self.hosts` -> `rec`.
            let map = self.hosts.read().await;
            let still_current = map.get(host_name).is_some_and(|cur| Arc::ptr_eq(cur, rec));
            if !still_current {
                drop(map);
                transport.close().await;
                return false;
            }
            let mut g = rec.lock().await;
            drop(map);
            if expected_gen.is_some_and(|eg| g.generation != eg) {
                drop(g);
                transport.close().await;
                return false;
            }
            let gen_id = g.bump_generation();
            if let Some(old_ev) = g.event_task.take()
                && cur_task != Some(old_ev.id())
            {
                old_ev.abort();
            }
            if let Some(old_rc) = g.reconnect_task.take()
                && cur_task != Some(old_rc.id())
            {
                old_rc.abort();
            }
            if let Some(old_t) = g.transport.take() {
                old_t.close().await;
            }
            if let Some(udp_blocked) = udp_blocked_hint {
                g.udp_blocked_hint = udp_blocked;
            }
            if let Some(boot) = bootstrap_info {
                g.shadow.server_version = Some(boot.server_version);
                g.shadow.os = Some(boot.os);
                g.shadow.arch = Some(boot.arch);
                g.shadow.linger_enabled = boot.linger_enabled;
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
            gen_id
        };

        // Populate initial version + session snapshot before returning so immediate
        // `host.list` / `host.sessions` queries see fresh state right away.
        let _ = refresh_shadow_snapshot(&transport, rec, installed_gen).await;

        // Re-verify record presence and generation atomically before spawning the
        // event loop so removed/disconnected/reconfigured hosts never leak a task.
        let map = self.hosts.read().await;
        let still_present = map.get(host_name).is_some_and(|cur| Arc::ptr_eq(cur, rec));
        let mut g = rec.lock().await;
        drop(map);
        if !still_present || g.generation != installed_gen {
            if !still_present && g.generation == installed_gen {
                g.bump_generation();
                if let Some(old_ev) = g.event_task.take() {
                    old_ev.abort();
                }
                if let Some(old_rc) = g.reconnect_task.take()
                    && cur_task != Some(old_rc.id())
                {
                    old_rc.abort();
                }
                if let Some(t) = g.transport.take() {
                    t.close().await;
                }
            }
            return false;
        }

        // Abort any prior event task before overwriting and spawn the live subscriber.
        if let Some(old_ev) = g.event_task.take()
            && cur_task != Some(old_ev.id())
        {
            old_ev.abort();
        }
        let hub = Arc::clone(self);
        let rec_c = Arc::clone(rec);
        let name_owned = host_name.to_owned();
        let ev_handle = tokio::spawn(async move {
            run_shadow_event_loop(hub, rec_c, name_owned, transport, installed_gen).await;
        });
        g.event_task = Some(ev_handle);
        true
    }

    pub(super) async fn mark_transport_broken(
        &self,
        raw_host: &str,
        failed_gen: u64,
        reason: &str,
    ) {
        let key = normalize_request_host(raw_host).unwrap_or_else(|_| raw_host.to_owned());
        if let Some(rec) = self.hosts.read().await.get(&key).cloned() {
            let mut g = rec.lock().await;
            if g.generation != failed_gen {
                return;
            }
            g.bump_generation();
            if let Some(t) = g.transport.take() {
                t.close().await;
            }
            g.shadow.state = if g.has_active_reconnect() {
                HostConnectionState::Reconnecting
            } else {
                HostConnectionState::Disconnected
            };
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
        self.reap_idle_ad_hoc_with_threshold(AD_HOC_IDLE_REAP).await;
    }

    /// Reaps ad-hoc hosts idle for at least `idle_after` with zero active streams.
    pub async fn reap_idle_ad_hoc_with_threshold(&self, idle_after: Duration) {
        let recs: Vec<Arc<Mutex<HostRecord>>> = self.hosts.read().await.values().cloned().collect();
        for rec in recs {
            let mut g = rec.lock().await;
            if g.shadow.ad_hoc
                && !g.shadow.autoconnect
                && g.transport.is_some()
                && g.active_streams.load(Ordering::Acquire) == 0
                && g.last_activity.elapsed() >= idle_after
            {
                g.bump_generation();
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
    }
}

async fn refresh_shadow_snapshot(
    transport: &RemoteTransport,
    rec: &Arc<Mutex<HostRecord>>,
    expected_gen: u64,
) -> io::Result<()> {
    tokio::time::timeout(
        SHADOW_REFRESH_TIMEOUT,
        refresh_shadow_snapshot_inner(transport, rec, expected_gen),
    )
    .await
    .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "shadow snapshot refresh timed out"))?
}

async fn refresh_shadow_snapshot_inner(
    transport: &RemoteTransport,
    rec: &Arc<Mutex<HostRecord>>,
    expected_gen: u64,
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
        let mut g = rec.lock().await;
        if g.generation != expected_gen {
            return Ok(());
        }
        g.shadow.apply_server_version(&ver);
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
    if g.generation != expected_gen {
        return Ok(());
    }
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
    expected_gen: u64,
) {
    let setup_ok = async {
        let mut stream = transport.open_stream().await.ok()?;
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
        tokio::time::timeout(SHADOW_REFRESH_TIMEOUT, write_json_frame(&mut stream, &req))
            .await
            .ok()?
            .ok()?;
        let ServerMessage::Response(ack) = tokio::time::timeout(
            SHADOW_REFRESH_TIMEOUT,
            read_json_frame::<_, ServerMessage>(&mut stream),
        )
        .await
        .ok()?
        .ok()?
        else {
            return None;
        };
        if ack.error.is_some() {
            return None;
        }
        if let Some(val) = ack.result
            && let Ok(attach_res) =
                serde_json::from_value::<nd7_proto::methods::SessionAttachResult>(val)
        {
            let mut g = rec.lock().await;
            if g.generation != expected_gen {
                return None;
            }
            g.shadow.last_event_seq = attach_res.current_seq;
        }
        Some(stream)
    }
    .await;

    if let Some(mut stream) = setup_ok {
        while let Ok(msg) = read_json_frame::<_, ServerMessage>(&mut stream).await {
            if let ServerMessage::Event(ev) = msg {
                let (still_current, needs_refresh) = {
                    let mut g = rec.lock().await;
                    if g.generation != expected_gen {
                        (false, false)
                    } else {
                        (true, g.shadow.observe_event(&ev))
                    }
                };
                if !still_current {
                    return;
                }
                if needs_refresh {
                    let _ = refresh_shadow_snapshot(&transport, &rec, expected_gen).await;
                }
            }
        }
    }

    // Event stream ended (or failed setup): only act if this record is still
    // registered and still on `expected_gen`, so stale loops can NEVER tear down
    // a newer healthy transport or leak state on removed hosts.
    if !hub.is_record_current(&host_name, &rec).await {
        return;
    }
    let reconnect_gen = {
        let mut g = rec.lock().await;
        if g.generation != expected_gen {
            return;
        }
        let next_gen = g.bump_generation();
        if let Some(t) = g.transport.take() {
            t.close().await;
        }
        g.shadow.transport = HostTransportKind::None;
        if g.shadow.autoconnect {
            g.shadow.state = HostConnectionState::Reconnecting;
            Some(next_gen)
        } else {
            g.shadow.state = HostConnectionState::Disconnected;
            None
        }
    };
    if let Some(gen_id) = reconnect_gen {
        hub.trigger_reconnect(&host_name, Some(gen_id)).await;
    }
}

async fn send_and_recv_rpc(stream: &mut BoxedStream, req: &Request) -> io::Result<Response> {
    tokio::time::timeout(REMOTE_RPC_TIMEOUT, async {
        write_json_frame(stream, req).await?;
        let mut skipped = 0usize;
        loop {
            let msg: ServerMessage = read_json_frame(stream).await?;
            match msg {
                ServerMessage::Response(resp) if resp.id == req.id => return Ok(resp),
                ServerMessage::Response(_) | ServerMessage::Event(_) => {
                    skipped += 1;
                    if skipped > MAX_SKIPPED_RPC_FRAMES {
                        return Err(io::Error::new(
                            io::ErrorKind::InvalidData,
                            format!(
                                "exceeded {MAX_SKIPPED_RPC_FRAMES} unexpected frames awaiting RPC response"
                            ),
                        ));
                    }
                }
            }
        }
    })
    .await
    .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "remote RPC timed out"))?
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
    buf.clear();
    buf.reserve(len.min(MAX_FRAME_INITIAL_RESERVE));
    if len > 0 {
        r.take(len as u64).read_to_end(buf).await?;
        if buf.len() != len {
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "truncated control frame payload",
            ));
        }
    }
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

    // 1. Open remote stream and forward the initial `file.upload` JSON handshake.
    let (mut remote_stream, stream_gen) = match hub.open_host_stream(&host).await {
        Ok(s) => s,
        Err(err) => {
            let _ = write_json_frame(&mut local_stream, &Response::err(orig_id, err)).await;
            return Ok(());
        }
    };
    let _active_guard = hub.acquire_active_stream_guard(&host).await;
    let ready_resp = match send_and_recv_rpc(&mut remote_stream, &req).await {
        Ok(mut resp) => {
            resp.id = orig_id;
            resp
        }
        Err(e) => {
            if e.kind() != io::ErrorKind::TimedOut {
                hub.mark_transport_broken(&host, stream_gen, &e.to_string())
                    .await;
            }
            let err = RpcError::new(
                ErrorCode::Internal,
                format!("remote file.upload to `{host}` failed: {e}"),
            );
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
        let write_ok = tokio::time::timeout(REMOTE_RPC_TIMEOUT, async {
            remote_stream.write_all(&wire_hdr).await?;
            if !chunk_buf.is_empty() {
                remote_stream.write_all(&chunk_buf).await?;
            }
            Ok::<(), io::Error>(())
        })
        .await;
        match write_ok {
            Ok(Ok(())) => {}
            Ok(Err(e)) => {
                hub.mark_transport_broken(&host, stream_gen, &e.to_string())
                    .await;
                let err = RpcError::new(
                    ErrorCode::Internal,
                    format!("remote upload stream write failed on `{host}`: {e}"),
                );
                let _ = write_json_frame(&mut local_stream, &Response::err(orig_id, err)).await;
                return Ok(());
            }
            Err(_) => {
                hub.mark_transport_broken(&host, stream_gen, "remote upload write timed out")
                    .await;
                let err = RpcError::new(
                    ErrorCode::Internal,
                    format!("remote upload stream write timed out on `{host}`"),
                );
                let _ = write_json_frame(&mut local_stream, &Response::err(orig_id, err)).await;
                return Ok(());
            }
        }
        if frame_type == FRAME_FILE_END {
            if let Err(e) = tokio::time::timeout(REMOTE_RPC_TIMEOUT, remote_stream.flush())
                .await
                .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "flush timed out"))
                .and_then(|r| r)
            {
                hub.mark_transport_broken(&host, stream_gen, &e.to_string())
                    .await;
                let err = RpcError::new(
                    ErrorCode::Internal,
                    format!("remote upload flush failed on `{host}`: {e}"),
                );
                let _ = write_json_frame(&mut local_stream, &Response::err(orig_id, err)).await;
                return Ok(());
            }
            break;
        }
    }

    // 3. Read final commit `Response` (`FileUploadCompleteResult`) from remote `aimd`.
    match tokio::time::timeout(
        REMOTE_RPC_TIMEOUT,
        read_json_frame::<_, Response>(&mut remote_stream),
    )
    .await
    {
        Ok(Ok(mut final_resp)) => {
            final_resp.id = orig_id;
            write_json_frame(&mut local_stream, &final_resp).await
        }
        Ok(Err(e)) => {
            hub.mark_transport_broken(&host, stream_gen, &e.to_string())
                .await;
            let err = RpcError::new(
                ErrorCode::Internal,
                format!("remote upload commit response failed on `{host}`: {e}"),
            );
            write_json_frame(&mut local_stream, &Response::err(orig_id, err)).await
        }
        Err(_) => {
            hub.mark_transport_broken(&host, stream_gen, "remote upload commit timed out")
                .await;
            let err = RpcError::new(
                ErrorCode::Internal,
                format!("remote upload commit response timed out on `{host}`"),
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
    let Ok(Ok(resp)) =
        tokio::time::timeout(PROBE_TIMEOUT, send_and_recv_rpc(&mut stream, &req)).await
    else {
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
        assert_eq!(
            initial_names,
            vec!["build-box".to_owned(), "gpu1".to_owned()]
        );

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
        assert_eq!(
            after_restore,
            vec!["build-box".to_owned(), "gpu1".to_owned()]
        );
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

        for bad in [
            "gpu1:4433",
            "https://gpu1",
            "gpu1/path",
            "",
            "   ",
            "[::1]:4433",
        ] {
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

    #[tokio::test]
    async fn install_connected_transport_rejects_stale_expected_gen_atomically() {
        let tmp = TempDirGuard::new("stale-gen-install");
        let config_path = hosts_config_in_dir(&tmp.0);
        let hub = RemoteHub::new_with_config_path(tmp.0.clone(), config_path);

        hub.host_add(HostAddParams {
            name: "gpu1".to_owned(),
            ssh_target: "ubuntu@gpu1".to_owned(),
            autoconnect: false,
            quic_port: Some(4433),
            quic_host: None,
            tags: vec![],
        })
        .await
        .expect("host_add");

        let rec = hub.hosts.read().await.get("gpu1").cloned().unwrap();
        let start_gen = rec.lock().await.generation;

        // Simulate a concurrent `host.disconnect` bumping generation before install runs.
        hub.disconnect_host("gpu1").await.expect("disconnect_host");
        let after_disconnect_gen = rec.lock().await.generation;
        assert!(after_disconnect_gen > start_gen);

        let (client_io, _server_io) = tokio::io::duplex(4096);
        let mux = SshMuxTransport::from_io(client_io, None, false);
        let transport = RemoteTransport::SshMux(Arc::clone(&mux));
        let boot = RemoteIssueTicketResult {
            quic_port: 4433,
            cert_spki_sha256: "deadbeef".to_owned(),
            bootstrap_token: "tok".to_owned(),
            remote_addrs: vec![],
            expires_in_secs: 60,
            server_version: "9.9.9-stale".to_owned(),
            protocol_version: 1,
            os: "linux".to_owned(),
            arch: "x86_64".to_owned(),
            linger_enabled: Some(true),
        };

        let installed = hub
            .install_connected_transport(
                &rec,
                "gpu1",
                transport,
                None,
                Some(start_gen),
                Some(true),
                Some(boot),
            )
            .await;
        assert!(
            !installed,
            "stale expected_gen must reject transport installation"
        );
        assert!(
            mux.is_closed(),
            "rejected transport must be closed immediately"
        );
        {
            let g = rec.lock().await;
            assert!(g.transport.is_none());
            assert_eq!(g.shadow.state, HostConnectionState::Disconnected);
            assert!(
                !g.udp_blocked_hint,
                "stale metadata must not overwrite host"
            );
            assert!(g.shadow.server_version.is_none());
            assert_eq!(g.generation, after_disconnect_gen);
        }

        // Now install with the matching current generation and verify success.
        let (client_io2, server_io2) = tokio::io::duplex(4096);
        drop(server_io2);
        let mux2 = SshMuxTransport::from_io(client_io2, None, false);
        let transport2 = RemoteTransport::SshMux(Arc::clone(&mux2));
        let installed_ok = hub
            .install_connected_transport(
                &rec,
                "gpu1",
                transport2,
                None,
                Some(after_disconnect_gen),
                Some(true),
                None,
            )
            .await;
        assert!(installed_ok, "matching expected_gen must install cleanly");
        {
            let g = rec.lock().await;
            assert!(g.udp_blocked_hint);
            assert!(g.generation > after_disconnect_gen);
        }
        hub.disconnect_host("gpu1")
            .await
            .expect("cleanup disconnect");
    }
}
