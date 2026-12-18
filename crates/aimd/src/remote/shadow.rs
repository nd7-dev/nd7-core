//! Local-first Fleet Shadow Cache per remote host.
//!
//! Maintained incrementally from each remote host's `session.attach` event
//! stream (`seq`), with automatic atomic full resync on reconnect, `seq` gaps,
//! or `server.resync_required` lag signals. Allows `aim host ls` and
//! `aim @all ls` to answer in <5 ms even while offline.

use std::{
    collections::BTreeMap,
    time::{SystemTime, UNIX_EPOCH},
};

use nd7_proto::{
    control::EventFrame,
    id::SessionId,
    layout::{AgentAttentionState, SessionSummary, SessionView},
    methods::{
        AttentionCounts, HostConnectionState, HostSessionsEntry, HostStatusView, HostTransportKind,
        ServerVersionResult,
    },
};

pub fn now_epoch_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

#[derive(Debug, Clone)]
pub struct ShadowHostState {
    pub name: String,
    pub ssh_target: String,
    pub state: HostConnectionState,
    pub transport: HostTransportKind,
    pub rtt_ms: Option<u32>,
    pub last_seen_ms: Option<u64>,
    pub reconnect_count: u64,
    pub server_version: Option<String>,
    pub os: Option<String>,
    pub arch: Option<String>,
    pub sandbox_backend: Option<String>,
    pub linger_enabled: Option<bool>,
    pub last_error: Option<String>,
    pub autoconnect: bool,
    pub ad_hoc: bool,
    pub tags: Vec<String>,
    pub quic_port: Option<u16>,
    pub quic_host: Option<String>,
    pub last_event_seq: u64,
    pub sessions: BTreeMap<SessionId, SessionView>,
    pub summaries: Vec<SessionSummary>,
}

impl ShadowHostState {
    pub fn new(
        name: String,
        ssh_target: String,
        autoconnect: bool,
        ad_hoc: bool,
        tags: Vec<String>,
        quic_port: Option<u16>,
        quic_host: Option<String>,
    ) -> Self {
        Self {
            name,
            ssh_target,
            state: HostConnectionState::Disconnected,
            transport: HostTransportKind::None,
            rtt_ms: None,
            last_seen_ms: None,
            reconnect_count: 0,
            server_version: None,
            os: None,
            arch: None,
            sandbox_backend: None,
            linger_enabled: None,
            last_error: None,
            autoconnect,
            ad_hoc,
            tags,
            quic_port,
            quic_host,
            last_event_seq: 0,
            sessions: BTreeMap::new(),
            summaries: Vec::new(),
        }
    }

    pub fn apply_server_version(&mut self, ver: &ServerVersionResult) {
        self.server_version = Some(ver.version.clone());
        self.os = ver.os.clone();
        self.arch = ver.arch.clone();
        self.sandbox_backend = ver.sandbox_backend.clone();
        self.linger_enabled = ver.linger_enabled;
    }

    /// Atomically replaces the cached session summaries and views from a fresh
    /// `session.list` + `session.view` snapshot.
    pub fn apply_full_snapshot(
        &mut self,
        summaries: Vec<SessionSummary>,
        views: Vec<SessionView>,
        seq: u64,
    ) {
        self.sessions.clear();
        for view in views {
            self.sessions.insert(view.id, view);
        }
        self.summaries = summaries;
        self.last_event_seq = seq;
        self.last_seen_ms = Some(now_epoch_ms());
    }

    /// Processes an incoming `EventFrame` from remote `session.attach`.
    /// Returns `true` when the caller should perform an atomic full snapshot
    /// refresh (on `server.resync_required`, any `seq` gap, or a structural
    /// session/window/block mutation).
    pub fn observe_event(&mut self, ev: &EventFrame) -> bool {
        self.last_seen_ms = Some(now_epoch_ms());
        if ev.event == "server.resync_required" {
            self.last_event_seq = ev.seq;
            return true;
        }
        if self.last_event_seq > 0 && ev.seq > self.last_event_seq.saturating_add(1) {
            self.last_event_seq = ev.seq;
            return true;
        }
        self.last_event_seq = self.last_event_seq.max(ev.seq);
        // Any structural or attention event triggers a cheap coalesced refresh
        // in the supervisor loop so ShadowCache never drifts.
        matches!(
            ev.event.as_str(),
            "session.created"
                | "session.destroyed"
                | "session.updated"
                | "session.labeled"
                | "session.reordered"
                | "sessions.reordered"
                | "window.created"
                | "window.closed"
                | "window.labeled"
                | "window.moved"
                | "block.created"
                | "block.closed"
                | "block.exited"
                | "block.updated"
                | "block.labeled"
                | "block.respawned"
                | "block.status_changed"
                | "block.process_changed"
        )
    }

    pub fn attention_counts(&self) -> AttentionCounts {
        let mut counts = AttentionCounts::default();
        if !self.sessions.is_empty() {
            for sess in self.sessions.values() {
                for win in &sess.windows {
                    for blk in &win.blocks {
                        match blk.attention_state {
                            AgentAttentionState::Working => counts.working += 1,
                            AgentAttentionState::Blocked => counts.blocked += 1,
                            AgentAttentionState::Done => counts.done += 1,
                            AgentAttentionState::Idle => counts.idle += 1,
                            AgentAttentionState::Unknown => {}
                        }
                    }
                }
            }
        } else {
            for s in &self.summaries {
                match s.attention_state {
                    AgentAttentionState::Working => counts.working += 1,
                    AgentAttentionState::Blocked => counts.blocked += 1,
                    AgentAttentionState::Done => counts.done += 1,
                    AgentAttentionState::Idle => counts.idle += 1,
                    AgentAttentionState::Unknown => {}
                }
            }
        }
        counts
    }

    pub fn block_count(&self) -> usize {
        if !self.sessions.is_empty() {
            self.sessions
                .values()
                .flat_map(|s| s.windows.iter())
                .fold(0usize, |acc, w| acc.saturating_add(w.blocks.len()))
        } else {
            self.summaries
                .iter()
                .fold(0usize, |acc, s| acc.saturating_add(s.block_count))
        }
    }

    pub fn to_status_view(&self) -> HostStatusView {
        HostStatusView {
            name: self.name.clone(),
            ssh_target: self.ssh_target.clone(),
            state: self.state,
            transport: self.transport,
            rtt_ms: self.rtt_ms,
            last_seen_ms: self.last_seen_ms,
            reconnect_count: self.reconnect_count,
            session_count: self.summaries.len().max(self.sessions.len()),
            block_count: self.block_count(),
            attention: self.attention_counts(),
            server_version: self.server_version.clone(),
            os: self.os.clone(),
            arch: self.arch.clone(),
            sandbox_backend: self.sandbox_backend.clone(),
            linger_enabled: self.linger_enabled,
            last_error: self.last_error.clone(),
            autoconnect: self.autoconnect,
            ad_hoc: self.ad_hoc,
            tags: self.tags.clone(),
            quic_port: self.quic_port,
            quic_host: self.quic_host.clone(),
        }
    }

    pub fn to_sessions_entry(&self) -> HostSessionsEntry {
        HostSessionsEntry {
            host: self.name.clone(),
            is_local: false,
            state: self.state,
            transport: self.transport,
            rtt_ms: self.rtt_ms,
            last_seen_ms: self.last_seen_ms,
            stale: self.state != HostConnectionState::Connected,
            sessions: self.summaries.clone(),
            last_error: self.last_error.clone(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn shadow_cache_detects_lag_resync_and_seq_gaps() {
        let mut s = ShadowHostState::new(
            "gpu1".into(),
            "gpu1".into(),
            false,
            true,
            vec!["gpu".into()],
            None,
            None,
        );
        s.apply_full_snapshot(vec![], vec![], 10);

        // Normal benign non-structural event at seq 11 does not force full resync.
        let benign = EventFrame {
            seq: 11,
            event: "focus.changed".into(),
            payload: json!({}),
        };
        assert!(!s.observe_event(&benign));
        assert_eq!(s.last_event_seq, 11);

        // Gap from 11 -> 15 forces resync.
        let gapped = EventFrame {
            seq: 15,
            event: "focus.changed".into(),
            payload: json!({}),
        };
        assert!(s.observe_event(&gapped));

        // Explicit lag signal forces resync.
        let lag = EventFrame {
            seq: 16,
            event: "server.resync_required".into(),
            payload: json!({ "dropped": 42 }),
        };
        assert!(s.observe_event(&lag));

        // Disconnected host entry reports stale = true while keeping cached summaries.
        s.state = HostConnectionState::Reconnecting;
        let entry = s.to_sessions_entry();
        assert!(entry.stale);
        assert_eq!(entry.state, HostConnectionState::Reconnecting);
    }
}
