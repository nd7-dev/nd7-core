//! Deterministic target resolution for `-s`, `-w`, `-b` flags and positional targets.
//!
//! Resolution order (per F3 spec):
//! 1. Full ID (`session:<uuid>`, `window:<uuid>`, `block:<uuid>`)
//! 2. Case-insensitive label match
//! 3. 1-based position (session list order / tab order / block leaf order)
//! 4. ID suffix (>= 4 hex characters)
//!
//! Any ambiguity or missing target returns `TargetError` (exit code 3) without
//! mutating server state.

use std::fmt;

use nd7_proto::{
    client::{ClientError, ControlClient},
    id::{BlockId, SessionId, WindowId},
    layout::{BlockView, SessionSummary, SessionView, WindowView},
    methods::{EmptyParams, SessionListResult, SessionViewParams},
};

/// Result of resolving `-s`, `-w`, `-b` target flags.
#[derive(Debug, Clone)]
pub struct ResolvedTarget {
    pub session: SessionView,
    pub window: WindowView,
    pub block: BlockView,
}

/// Errors produced during deterministic target resolution (exit code 3, or client error).
#[derive(Debug)]
pub enum TargetError {
    NotFound {
        kind: &'static str,
        query: String,
    },
    Ambiguous {
        kind: &'static str,
        query: String,
        candidates: Vec<String>,
    },
    NoSessions,
    Client(ClientError),
}

impl TargetError {
    pub fn exit_code(&self) -> u8 {
        match self {
            TargetError::NotFound { .. }
            | TargetError::Ambiguous { .. }
            | TargetError::NoSessions => 3,
            TargetError::Client(e) => e.exit_code(),
        }
    }
}

impl fmt::Display for TargetError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            TargetError::NotFound { kind, query } => write!(f, "{kind} not found: `{query}`"),
            TargetError::Ambiguous {
                kind,
                query,
                candidates,
            } => {
                writeln!(f, "ambiguous {kind} target `{query}`; candidates:")?;
                for c in candidates {
                    writeln!(f, "  {c}")?;
                }
                Ok(())
            }
            TargetError::NoSessions => write!(f, "no active sessions"),
            TargetError::Client(e) => write!(f, "{e}"),
        }
    }
}

impl From<ClientError> for TargetError {
    fn from(e: ClientError) -> Self {
        TargetError::Client(e)
    }
}

/// Fetches all full session views from `nd7d`.
pub fn load_all_sessions(client: &mut ControlClient) -> Result<Vec<SessionView>, TargetError> {
    let list: SessionListResult = client.call("session.list", &EmptyParams {})?;
    let mut views = Vec::with_capacity(list.sessions.len());
    for s in list.sessions {
        let view: SessionView =
            client.call("session.view", &SessionViewParams { session: s.id })?;
        views.push(view);
    }
    Ok(views)
}

/// Resolves a single session query against `sessions` (a full `block:<uuid>` also
/// resolves to the session containing that block).
pub fn resolve_session_in(sessions: &[SessionView], query: &str) -> Result<SessionId, TargetError> {
    // 1. Full session ID or full block ID.
    if let Ok(sid) = query.parse::<SessionId>() {
        return sessions
            .iter()
            .find(|s| s.id == sid)
            .map(|s| s.id)
            .ok_or_else(|| TargetError::NotFound {
                kind: "session",
                query: query.to_owned(),
            });
    }
    if let Ok(bid) = query.parse::<BlockId>() {
        for s in sessions {
            if s.windows
                .iter()
                .any(|w| w.blocks.iter().any(|b| b.id == bid))
            {
                return Ok(s.id);
            }
        }
        return Err(TargetError::NotFound {
            kind: "block",
            query: query.to_owned(),
        });
    }

    // 2. Case-insensitive label match.
    let label_matches: Vec<&SessionView> = sessions
        .iter()
        .filter(|s| {
            s.label
                .as_deref()
                .is_some_and(|l| l.eq_ignore_ascii_case(query))
        })
        .collect();
    if !label_matches.is_empty() {
        return pick_one("session", query, &label_matches, format_session);
    }

    // 3. 1-based position.
    if let Ok(pos) = query.parse::<usize>()
        && pos >= 1
        && pos <= sessions.len()
    {
        return Ok(sessions[pos - 1].id);
    }

    // 4. >=4-hex suffix on session ID.
    let suffix_matches: Vec<&SessionView> = sessions
        .iter()
        .filter(|s| s.id.matches_hex_suffix(query))
        .collect();
    if !suffix_matches.is_empty() {
        return pick_one("session", query, &suffix_matches, format_session);
    }

    Err(TargetError::NotFound {
        kind: "session",
        query: query.to_owned(),
    })
}

/// Resolves a window query within a session.
pub fn resolve_window_in<'a>(
    session: &'a SessionView,
    query: &str,
) -> Result<&'a WindowView, TargetError> {
    // 1. Full window ID.
    if let Ok(wid) = query.parse::<WindowId>() {
        return session
            .windows
            .iter()
            .find(|w| w.id == wid)
            .ok_or_else(|| TargetError::NotFound {
                kind: "window",
                query: query.to_owned(),
            });
    }

    // 2. Case-insensitive label match.
    let label_matches: Vec<&WindowView> = session
        .windows
        .iter()
        .filter(|w| {
            w.label
                .as_deref()
                .is_some_and(|l| l.eq_ignore_ascii_case(query))
        })
        .collect();
    if !label_matches.is_empty() {
        return pick_one_ref("window", query, &label_matches, format_window);
    }

    // 3. 1-based tab position.
    if let Ok(pos) = query.parse::<usize>()
        && pos >= 1
        && pos <= session.windows.len()
    {
        return Ok(&session.windows[pos - 1]);
    }

    // 4. >=4-hex suffix.
    let suffix_matches: Vec<&WindowView> = session
        .windows
        .iter()
        .filter(|w| w.id.matches_hex_suffix(query))
        .collect();
    if !suffix_matches.is_empty() {
        return pick_one_ref("window", query, &suffix_matches, format_window);
    }

    Err(TargetError::NotFound {
        kind: "window",
        query: query.to_owned(),
    })
}

/// Resolves a block query within a list of `(session, window, block)` candidates.
fn resolve_block_among<'a>(
    candidates: &[(&'a SessionView, &'a WindowView, &'a BlockView)],
    query: &str,
) -> Result<(&'a SessionView, &'a WindowView, &'a BlockView), TargetError> {
    // 1. Full block ID.
    if let Ok(bid) = query.parse::<BlockId>() {
        return candidates
            .iter()
            .copied()
            .find(|(_, _, b)| b.id == bid)
            .ok_or_else(|| TargetError::NotFound {
                kind: "block",
                query: query.to_owned(),
            });
    }

    // 2. Case-insensitive label match.
    let label_matches: Vec<_> = candidates
        .iter()
        .copied()
        .filter(|(_, _, b)| {
            b.label
                .as_deref()
                .is_some_and(|l| l.eq_ignore_ascii_case(query))
        })
        .collect();
    if !label_matches.is_empty() {
        return pick_one_tuple("block", query, &label_matches);
    }

    // 3. 1-based position (within the scoped candidate list).
    if let Ok(pos) = query.parse::<usize>()
        && pos >= 1
        && pos <= candidates.len()
    {
        return Ok(candidates[pos - 1]);
    }

    // 4. >=4-hex suffix.
    let suffix_matches: Vec<_> = candidates
        .iter()
        .copied()
        .filter(|(_, _, b)| b.id.matches_hex_suffix(query))
        .collect();
    if !suffix_matches.is_empty() {
        return pick_one_tuple("block", query, &suffix_matches);
    }

    Err(TargetError::NotFound {
        kind: "block",
        query: query.to_owned(),
    })
}

/// Resolves `-s`, `-w`, `-b` flags (with `ND7_BLOCK` fallback) into a concrete
/// `(session, window, block)` triple.
pub fn resolve_target(
    client: &mut ControlClient,
    session_arg: Option<&str>,
    window_arg: Option<&str>,
    block_arg: Option<&str>,
) -> Result<ResolvedTarget, TargetError> {
    let sessions = load_all_sessions(client)?;
    let env_block = std::env::var("ND7_BLOCK").ok().filter(|s| !s.is_empty());
    resolve_target_in(
        &sessions,
        session_arg,
        window_arg,
        block_arg,
        env_block.as_deref(),
    )
}

/// Pure resolution over already-fetched sessions (unit-testable without a server).
pub fn resolve_target_in(
    sessions: &[SessionView],
    session_arg: Option<&str>,
    window_arg: Option<&str>,
    block_arg: Option<&str>,
    env_block: Option<&str>,
) -> Result<ResolvedTarget, TargetError> {
    if sessions.is_empty() {
        return Err(TargetError::NoSessions);
    }

    // If `-s` is a full block ID and `-b` wasn't given, treat it as selecting that block directly.
    if block_arg.is_none()
        && window_arg.is_none()
        && let Some(s_arg) = session_arg
        && s_arg.parse::<BlockId>().is_ok()
    {
        let all_blocks = collect_blocks(sessions);
        let (s, w, b) = resolve_block_among(&all_blocks, s_arg)?;
        return Ok(ResolvedTarget {
            session: s.clone(),
            window: w.clone(),
            block: b.clone(),
        });
    }

    // Case 1: `-b` given without `-s` or `-w` -> search across all sessions.
    if let Some(b_arg) = block_arg
        && session_arg.is_none()
        && window_arg.is_none()
    {
        let all_blocks = collect_blocks(sessions);
        let (s, w, b) = resolve_block_among(&all_blocks, b_arg)?;
        return Ok(ResolvedTarget {
            session: s.clone(),
            window: w.clone(),
            block: b.clone(),
        });
    }

    // Case 2: No flags given -> fall back to ND7_BLOCK, else sole session.
    if session_arg.is_none() && window_arg.is_none() && block_arg.is_none() {
        if let Some(env_b) = env_block {
            let all_blocks = collect_blocks(sessions);
            let (s, w, b) = resolve_block_among(&all_blocks, env_b)?;
            return Ok(ResolvedTarget {
                session: s.clone(),
                window: w.clone(),
                block: b.clone(),
            });
        }
        if sessions.len() == 1 {
            let s = &sessions[0];
            let w = active_window_of(s)?;
            let b = focused_block_of(w)?;
            return Ok(ResolvedTarget {
                session: s.clone(),
                window: w.clone(),
                block: b.clone(),
            });
        }
        return Err(TargetError::Ambiguous {
            kind: "session",
            query: "<default>".to_owned(),
            candidates: sessions.iter().map(format_session).collect(),
        });
    }

    // Case 3: `-s` given (or `-w` given with default session).
    let session = match session_arg {
        Some(s_arg) => {
            let sid = resolve_session_in(sessions, s_arg)?;
            sessions.iter().find(|s| s.id == sid).unwrap()
        }
        None => {
            if let Some(env_b) = env_block
                && let Ok(bid) = env_b.parse::<BlockId>()
                && let Some(s) = sessions.iter().find(|s| {
                    s.windows
                        .iter()
                        .any(|w| w.blocks.iter().any(|b| b.id == bid))
                })
            {
                s
            } else if sessions.len() == 1 {
                &sessions[0]
            } else {
                return Err(TargetError::Ambiguous {
                    kind: "session",
                    query: "<default>".to_owned(),
                    candidates: sessions.iter().map(format_session).collect(),
                });
            }
        }
    };

    // Resolve window (if `-w` specified, else active window unless `-b` searches whole session).
    if let Some(w_arg) = window_arg {
        let window = resolve_window_in(session, w_arg)?;
        let block = match block_arg {
            Some(b_arg) => {
                let cands: Vec<_> = window.blocks.iter().map(|b| (session, window, b)).collect();
                resolve_block_among(&cands, b_arg)?.2
            }
            None => focused_block_of(window)?,
        };
        return Ok(ResolvedTarget {
            session: session.clone(),
            window: window.clone(),
            block: block.clone(),
        });
    }

    if let Some(b_arg) = block_arg {
        let mut cands = Vec::new();
        for w in &session.windows {
            for b in &w.blocks {
                cands.push((session, w, b));
            }
        }
        let (s, w, b) = resolve_block_among(&cands, b_arg)?;
        return Ok(ResolvedTarget {
            session: s.clone(),
            window: w.clone(),
            block: b.clone(),
        });
    }

    let window = active_window_of(session)?;
    let block = focused_block_of(window)?;
    Ok(ResolvedTarget {
        session: session.clone(),
        window: window.clone(),
        block: block.clone(),
    })
}

/// Resolves a list of session targets upfront before mutating anything (used by `nd7 kill`).
pub fn resolve_all_sessions(
    client: &mut ControlClient,
    queries: &[String],
) -> Result<Vec<SessionId>, TargetError> {
    let sessions = load_all_sessions(client)?;
    let mut resolved = Vec::with_capacity(queries.len());
    for q in queries {
        let sid = resolve_session_in(&sessions, q)?;
        if !resolved.contains(&sid) {
            resolved.push(sid);
        }
    }
    Ok(resolved)
}

/// Resolves a session summary list for `nd7 ls` / `-s`.
pub fn format_summary_id(summary: &SessionSummary, short: bool) -> String {
    if short {
        summary.id.short()
    } else {
        summary.id.to_string()
    }
}

fn collect_blocks(sessions: &[SessionView]) -> Vec<(&SessionView, &WindowView, &BlockView)> {
    let mut out = Vec::new();
    for s in sessions {
        for w in &s.windows {
            for b in &w.blocks {
                out.push((s, w, b));
            }
        }
    }
    out
}

fn active_window_of(session: &SessionView) -> Result<&WindowView, TargetError> {
    session
        .windows
        .iter()
        .find(|w| w.id == session.active_window)
        .or_else(|| session.windows.first())
        .ok_or_else(|| TargetError::NotFound {
            kind: "window",
            query: session.active_window.to_string(),
        })
}

fn focused_block_of(window: &WindowView) -> Result<&BlockView, TargetError> {
    window
        .blocks
        .iter()
        .find(|b| b.id == window.focused_block)
        .or_else(|| window.blocks.first())
        .ok_or_else(|| TargetError::NotFound {
            kind: "block",
            query: window.focused_block.to_string(),
        })
}

fn format_session(s: &SessionView) -> String {
    match &s.label {
        Some(l) => format!("{} ({l})", s.id),
        None => s.id.to_string(),
    }
}

fn format_window(w: &WindowView) -> String {
    match &w.label {
        Some(l) => format!("{} [{}] ({l})", w.id, w.index + 1),
        None => format!("{} [{}]", w.id, w.index + 1),
    }
}

fn format_block(b: &BlockView) -> String {
    match &b.label {
        Some(l) => format!("{} ({l})", b.id),
        None => b.id.to_string(),
    }
}

fn pick_one(
    kind: &'static str,
    query: &str,
    matches: &[&SessionView],
    fmt: fn(&SessionView) -> String,
) -> Result<SessionId, TargetError> {
    match matches {
        [one] => Ok(one.id),
        many => Err(TargetError::Ambiguous {
            kind,
            query: query.to_owned(),
            candidates: many.iter().map(|m| fmt(m)).collect(),
        }),
    }
}

fn pick_one_ref<'a, T>(
    kind: &'static str,
    query: &str,
    matches: &[&'a T],
    fmt: fn(&T) -> String,
) -> Result<&'a T, TargetError> {
    match matches {
        [one] => Ok(*one),
        many => Err(TargetError::Ambiguous {
            kind,
            query: query.to_owned(),
            candidates: many.iter().map(|m| fmt(m)).collect(),
        }),
    }
}

fn pick_one_tuple<'a>(
    kind: &'static str,
    query: &str,
    matches: &[(&'a SessionView, &'a WindowView, &'a BlockView)],
) -> Result<(&'a SessionView, &'a WindowView, &'a BlockView), TargetError> {
    match matches {
        [one] => Ok(*one),
        many => Err(TargetError::Ambiguous {
            kind,
            query: query.to_owned(),
            candidates: many.iter().map(|(_, _, b)| format_block(b)).collect(),
        }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use nd7_proto::layout::LayoutNode;

    fn mk_session(label: Option<&str>, block_label: Option<&str>) -> SessionView {
        let sid = SessionId::new_v7();
        let wid = WindowId::new_v7();
        let bid = BlockId::new_v7();
        SessionView {
            id: sid,
            label: label.map(str::to_owned),
            revision: 1,
            active_window: wid,
            attention_state: nd7_proto::layout::AgentAttentionState::Unknown,
            completion_seq: 0,
            windows: vec![WindowView {
                id: wid,
                label: Some("tab1".to_owned()),
                index: 0,
                layout: LayoutNode::Leaf { block: bid },
                focused_block: bid,
                zoomed_block: None,
                attention_state: nd7_proto::layout::AgentAttentionState::Unknown,
                completion_seq: 0,
                blocks: vec![BlockView {
                    id: bid,
                    label: block_label.map(str::to_owned),
                    cwd: "/tmp".to_owned(),
                    argv: vec!["/bin/sh".to_owned()],
                    pid: Some(123),
                    alive: true,
                    exit_code: None,
                    sandboxed: true,
                    cols: 80,
                    rows: 24,
                    title: None,
                    creator: None,
                    attention_state: nd7_proto::layout::AgentAttentionState::Unknown,
                    agent_name: None,
                    agent_session_id: None,
                    state_change_seq: 0,
                    completion_seq: 0,
                    foreground_process: None,
                    process_ancestors: Vec::new(),
                }],
            }],
        }
    }

    #[test]
    fn resolution_order_handles_id_label_position_suffix_and_ambiguity() {
        let s1 = mk_session(Some("Alpha"), Some("worker"));
        let s2 = mk_session(Some("Beta"), Some("worker"));
        let sessions = vec![s1.clone(), s2.clone()];

        // Full ID.
        assert_eq!(
            resolve_session_in(&sessions, &s2.id.to_string()).unwrap(),
            s2.id
        );
        // Full block ID resolves to containing session.
        let b2 = s2.windows[0].blocks[0].id;
        assert_eq!(
            resolve_session_in(&sessions, &b2.to_string()).unwrap(),
            s2.id
        );
        // Case-insensitive label.
        assert_eq!(resolve_session_in(&sessions, "alpha").unwrap(), s1.id);
        // 1-based position.
        assert_eq!(resolve_session_in(&sessions, "2").unwrap(), s2.id);
        // >=4-hex suffix.
        assert_eq!(
            resolve_session_in(&sessions, &s1.id.short()).unwrap(),
            s1.id
        );
        // Ambiguous block label exits with Ambiguous (code 3).
        let err = resolve_target_in(&sessions, None, None, Some("worker"), None).unwrap_err();
        assert_eq!(err.exit_code(), 3);
        assert!(matches!(err, TargetError::Ambiguous { .. }));
        // Full block ID passed as `-s` resolves directly to that block.
        let tgt = resolve_target_in(&sessions, Some(&b2.to_string()), None, None, None).unwrap();
        assert_eq!(tgt.block.id, b2);
        // Default target uses ND7_BLOCK when set.
        let tgt2 = resolve_target_in(&sessions, None, None, None, Some(&b2.to_string())).unwrap();
        assert_eq!(tgt2.block.id, b2);
    }
}
