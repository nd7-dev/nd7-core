//! The nd7 event: envelope plus kind-specific body, and the transform from a
//! parsed Claude Code hook payload into it.
//!
//! This follows docs/SCHEMA.md draft 0. Everything Claude Code specific lives
//! in [`Body`]; the [`Event`] envelope is source-agnostic so that future
//! producers (`intent:codex`, `effect:*`) build the same struct.
//!
//! Field order matters: the writer hashes the exact bytes it writes, and
//! serde_json emits struct fields in declaration order. Do not reorder.

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

use super::{
    input::{Common, HookEvent, HookInput},
    invocation::Invocation,
};

/// Schema version written into every frame. `0` while drafting.
pub const SCHEMA_VERSION: u16 = 0;

/// Producer and evidence class for events built from Claude Code hooks.
pub const SOURCE_CLAUDE_CODE: &str = "intent:claude-code";

/// Producer and evidence class for audit events emitted by `aimd`.
pub const SOURCE_SERVER_AIMD: &str = "server:aimd";

/// One frame of the session log.
///
/// Frames are written here and read back only by the tests, so `Deserialize`
/// is theirs alone. [`Detail`] is untagged, so a frame read back takes the
/// first variant that fits: a `session_end` body returns as
/// [`Detail::SessionStart`].
#[derive(Debug, Clone, PartialEq, Serialize)]
#[cfg_attr(test, derive(Deserialize))]
pub struct Event {
    pub v: u16,
    pub session_id: String,
    pub seq: u64,
    /// Unix epoch nanoseconds, UTC, taken when the hook process started.
    pub ts: i64,
    pub host: String,
    pub source: String,
    pub kind: Kind,
    /// BLAKE3 hex of the previous frame's bytes. For `seq` 0 it is
    /// [`genesis_prev`] of the session id, so a chain cannot be moved between
    /// sessions. Set by the writer; empty until then.
    pub prev: String,
    pub body: Body,
    /// BLAKE3 hex over this frame's bytes with this member absent. Always the
    /// last member, which is what lets [`Event::seal`] splice it in without a
    /// second serialization. `None` on an event being written, `Some` on a
    /// frame read back from the log.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hash: Option<String>,
}

/// `prev` of a session's first frame: BLAKE3 of the session id.
pub fn genesis_prev(session_id: &str) -> String {
    blake3::hash(session_id.as_bytes()).to_hex().to_string()
}

/// Split a sealed line into (bytes before `,"hash":"`, embedded hash hex).
///
/// The bytes the hash covers are `prefix` followed by a single `}`: the splice
/// in [`Event::seal`] replaced that closing brace with the `hash` member. Feed
/// them to [`hash_sealed_prefix`] rather than joining them, so checking a frame
/// allocates nothing. Returns `None` if the line does not end in a `hash`
/// member holding 64 ASCII hex digits.
pub fn split_sealed(line: &[u8]) -> Option<(&[u8], &str)> {
    let line = line.strip_suffix(b"\n").unwrap_or(line);
    let rest = line.strip_suffix(b"\"}")?;
    // The member is fixed width, so cut it off the end instead of searching.
    let (prefix, hash) = rest.split_at_checked(rest.len().checked_sub(64)?)?;
    let prefix = prefix.strip_suffix(b",\"hash\":\"")?;
    if !hash.iter().all(u8::is_ascii_hexdigit) {
        return None;
    }
    // Hex digits, so this is ASCII and the conversion cannot fail.
    Some((prefix, std::str::from_utf8(hash).ok()?))
}

/// BLAKE3 over what a sealed frame's `hash` covers: the prefix from
/// [`split_sealed`] and the `}` that closed the frame before the splice.
pub fn hash_sealed_prefix(prefix: &[u8]) -> blake3::Hash {
    blake3::Hasher::new().update(prefix).update(b"}").finalize()
}

/// Event kinds of Phase 1 and `server:aimd` (SCHEMA.md section 2).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Kind {
    SessionStart,
    Prompt,
    ToolCall,
    ToolResult,
    SessionEnd,
    TurnEnd,
    /// Any hook event without a dedicated kind. `body.raw` holds the payload.
    Hook,
    /// Multiplexer RPC or data-plane handshake recorded by `aimd`.
    ApiCall,
    /// API-injected terminal input (`block.input`) recorded by `aimd`.
    Input,
    /// Block process spawn recorded by `aimd`.
    Spawn,
    /// Capability grant added or removed by the owner.
    GrantChange,
    /// Interactive F6 permission request submitted by a block or owner.
    PermissionRequest,
    /// Interactive F6 permission request resolved (approved, denied, cancelled, timeout).
    PermissionDecision,
    /// Single-use F6 `once` permission grant atomically consumed.
    PermissionConsumed,
    /// Block Seatbelt filesystem policy updated, revoked, or expired.
    PolicyChange,
}

/// Body of an `intent:claude-code` event: the common section shared by every
/// kind, then the kind-specific fields flattened alongside it.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[cfg_attr(test, derive(Deserialize))]
pub struct Body {
    /// Agent's working directory at the hook. Join key for effects.
    pub cwd: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub transcript_path: Option<String>,
    /// Kept even though `kind` is derived from it.
    pub hook_event_name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub permission_mode: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub prompt_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_type: Option<String>,
    /// Parent pid of the `nd7 hook` process. Join key for process-tree
    /// attribution.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hook_ppid: Option<u32>,
    #[serde(flatten)]
    pub detail: Detail,
}

/// Kind-specific body fields. Untagged: `Event::kind` is the discriminant.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[cfg_attr(test, derive(Deserialize))]
#[serde(untagged)]
pub enum Detail {
    SessionStart {
        /// Payload `source` (`startup`, `resume`, `clear`, `compact`, `fork`),
        /// renamed to avoid clashing with the envelope's `source`.
        reason: String,
    },
    Prompt {
        /// Payload `prompt`, verbatim.
        text: String,
    },
    ToolCall {
        tool_use_id: String,
        tool_name: String,
        /// Full input, verbatim.
        tool_input: Value,
        /// `tool_input.command` for `Bash`, hoisted for effect matching.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        argv: Option<String>,
        /// File paths hoisted from `tool_input` for known tools.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        paths: Option<Vec<String>>,
    },
    ToolResult {
        tool_use_id: String,
        tool_name: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        tool_input: Option<Value>,
        /// `PostToolUse::tool_response`, or the `error` string for
        /// `PostToolUseFailure`.
        tool_response: Value,
        /// `false` for `PostToolUseFailure`.
        ok: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        duration_ms: Option<u64>,
    },
    SessionEnd {
        reason: String,
    },
    TurnEnd {
        stop_hook_active: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        last_assistant_message: Option<String>,
    },
    Hook {
        /// The full hook payload.
        raw: Map<String, Value>,
    },
}

impl Event {
    /// Transform a parsed payload plus the invocation facts into one event.
    /// `seq`, `prev` and `hash` are left for the writer.
    pub fn new(input: HookInput, inv: Invocation) -> Event {
        let HookInput {
            mut common,
            event,
            raw,
        } = input;
        let (kind, detail) = Detail::from_hook_event(event, raw);
        // The envelope takes the session id; the body never carries it.
        let session_id = std::mem::take(&mut common.session_id);
        let body = Body::new(common, inv.hook_ppid, detail);
        Event {
            v: SCHEMA_VERSION,
            session_id,
            seq: 0,
            ts: inv.ts,
            host: inv.host,
            source: SOURCE_CLAUDE_CODE.to_owned(),
            kind,
            prev: String::new(),
            body,
            hash: None,
        }
    }

    /// Produce the frame line for the log and its hash, serializing once.
    ///
    /// The event is serialized with `hash` absent, those exact bytes are
    /// hashed, and the hash is spliced in as the final member. `verify`
    /// undoes the splice with [`split_sealed`] and hashes the same bytes.
    /// Serializing an `Event` cannot fail: every field is a plain type or a
    /// JSON value.
    pub fn seal(&self) -> (String, String) {
        debug_assert!(self.hash.is_none(), "seal() takes an unsealed event");
        seal_serializable(self)
    }
}

/// Kind-specific body for `source: server:aimd` audit frames (SCHEMA.md §2.1).
#[derive(Debug, Clone, PartialEq, Serialize)]
#[cfg_attr(test, derive(Deserialize))]
#[serde(untagged)]
pub enum ServerBody {
    ApiCall {
        principal: Value,
        method: String,
        params: Value,
        result_code: String,
    },
    Input {
        block: String,
        principal: Value,
        parts: Value,
    },
    Spawn {
        block: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        creator: Option<String>,
        argv: Vec<String>,
        cwd: String,
        policy_hash: String,
        sandboxed: bool,
    },
    GrantChange {
        verb: String,
        target_block: String,
        grantee_block: String,
        capabilities: Vec<String>,
    },
    PermissionRequest {
        request_id: String,
        block: String,
        session: String,
        kind: String,
        canonical_target: String,
        requested_scope: String,
        reason: String,
    },
    PermissionDecision {
        request_id: String,
        block: String,
        decision: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        granted_scope: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        grant_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        channel: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        approver: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        note: Option<String>,
    },
    PermissionConsumed {
        request_id: String,
        grant_id: String,
        block: String,
        kind: String,
        canonical_target: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        command_argv: Option<Vec<String>>,
    },
    PolicyChange {
        verb: String,
        block: String,
        canonical_target: String,
        scope: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        grant_id: Option<String>,
        policy_hash: String,
    },
}

/// One server audit frame emitted by `aimd`, sharing the exact envelope layout
/// of [`Event`] so `SessionLog::verify`, `nd7 verify`, and `nd7 ship` handle
/// both unchanged.
///
/// Field order matters: do not reorder.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[cfg_attr(test, derive(Deserialize))]
pub struct ServerEvent {
    pub v: u16,
    pub session_id: String,
    pub seq: u64,
    pub ts: i64,
    pub host: String,
    pub source: String,
    pub kind: Kind,
    pub prev: String,
    pub body: ServerBody,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hash: Option<String>,
}

impl ServerEvent {
    /// Builds an unsealed `server:aimd` audit frame; `seq`, `prev`, and `hash`
    /// are assigned by [`crate::session_log::SessionLog::append_server_event`].
    pub fn new(session_id: String, inv: Invocation, kind: Kind, body: ServerBody) -> Self {
        Self {
            v: SCHEMA_VERSION,
            session_id,
            seq: 0,
            ts: inv.ts,
            host: inv.host,
            source: SOURCE_SERVER_AIMD.to_owned(),
            kind,
            prev: String::new(),
            body,
            hash: None,
        }
    }

    /// Serializes once and splices the BLAKE3 hash as the final JSON member.
    pub fn seal(&self) -> (String, String) {
        debug_assert!(self.hash.is_none(), "seal() takes an unsealed event");
        seal_serializable(self)
    }
}

fn seal_serializable<T: Serialize>(value: &T) -> (String, String) {
    let mut line = serde_json::to_string(value).expect("audit event is always serializable");
    let hash = blake3::hash(line.as_bytes()).to_hex().to_string();
    line.pop(); // the closing brace
    line.push_str(",\"hash\":\"");
    line.push_str(&hash);
    line.push_str("\"}\n");
    (line, hash)
}

impl Body {
    fn new(common: Common, hook_ppid: u32, detail: Detail) -> Body {
        Body {
            cwd: common.cwd,
            transcript_path: common.transcript_path,
            hook_event_name: common.hook_event_name,
            permission_mode: common.permission_mode.as_ref().map(enum_str),
            prompt_id: common.prompt_id,
            agent_id: common.agent_id,
            agent_type: common.agent_type,
            hook_ppid: Some(hook_ppid),
            detail,
        }
    }
}

impl Detail {
    fn from_hook_event(event: HookEvent, raw: Map<String, Value>) -> (Kind, Detail) {
        match event {
            HookEvent::SessionStart(e) => (
                Kind::SessionStart,
                Detail::SessionStart {
                    reason: enum_str(&e.source),
                },
            ),
            HookEvent::UserPromptSubmit(e) => (Kind::Prompt, Detail::Prompt { text: e.prompt }),
            HookEvent::PreToolUse(e) => {
                let argv = hoist_argv(&e.tool.tool_name, &e.tool.tool_input);
                let paths = hoist_paths(&e.tool.tool_input);
                (
                    Kind::ToolCall,
                    Detail::ToolCall {
                        tool_use_id: e.tool.tool_use_id,
                        tool_name: e.tool.tool_name,
                        tool_input: e.tool.tool_input,
                        argv,
                        paths,
                    },
                )
            }
            HookEvent::PostToolUse(e) => (
                Kind::ToolResult,
                Detail::ToolResult {
                    tool_use_id: e.tool.tool_use_id,
                    tool_name: e.tool.tool_name,
                    tool_input: Some(e.tool.tool_input),
                    tool_response: e.tool_response,
                    ok: true,
                    duration_ms: e.duration_ms,
                },
            ),
            HookEvent::PostToolUseFailure(e) => (
                Kind::ToolResult,
                Detail::ToolResult {
                    tool_use_id: e.tool.tool_use_id,
                    tool_name: e.tool.tool_name,
                    tool_input: Some(e.tool.tool_input),
                    tool_response: Value::String(e.error),
                    ok: false,
                    duration_ms: e.duration_ms,
                },
            ),
            HookEvent::SessionEnd(e) => (
                Kind::SessionEnd,
                Detail::SessionEnd {
                    reason: enum_str(&e.reason),
                },
            ),
            HookEvent::Stop(e) => (
                Kind::TurnEnd,
                Detail::TurnEnd {
                    stop_hook_active: e.stop_hook_active,
                    last_assistant_message: e.last_assistant_message,
                },
            ),
            // An event with no typed body is kept whole.
            HookEvent::Other { .. } => (Kind::Hook, Detail::Hook { raw }),
        }
    }
}

/// Wire string of a payload enum whose variants are all plain strings. The
/// three the body carries over — the two session reasons and the permission
/// mode — serialize to a JSON string and to nothing else.
fn enum_str<T: Serialize>(value: &T) -> String {
    let Ok(Value::String(s)) = serde_json::to_value(value) else {
        panic!("a string-only payload enum serialized to something else")
    };
    s
}

fn hoist_argv(tool_name: &str, input: &Value) -> Option<String> {
    match tool_name {
        "Bash" | "PowerShell" => input.get("command")?.as_str().map(str::to_owned),
        _ => None,
    }
}

/// Input keys that name a file for the built-in tools.
const PATH_KEYS: &[&str] = &["file_path", "notebook_path"];

fn hoist_paths(input: &Value) -> Option<Vec<String>> {
    let paths: Vec<String> = PATH_KEYS
        .iter()
        .filter_map(|k| input.get(k)?.as_str().map(str::to_owned))
        .collect();
    if paths.is_empty() { None } else { Some(paths) }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::hook::{HookInput, Invocation};

    fn transform(raw: &str) -> Event {
        let input: HookInput = raw.parse().unwrap_or_else(|e| panic!("{e}"));
        Event::new(
            input,
            Invocation {
                ts: 1_700_000_000_000_000_000,
                host: "laptop".into(),
                hook_ppid: 4242,
            },
        )
    }

    const BASE: &str = r#""session_id": "abc123", "transcript_path": "/t.jsonl", "cwd": "/p", "permission_mode": "auto""#;

    #[test]
    fn pre_tool_use_bash_becomes_tool_call_with_argv() {
        let ev = transform(&format!(
            r#"{{{BASE}, "hook_event_name": "PreToolUse", "tool_name": "Bash",
                 "tool_input": {{"command": "npm test", "description": "Run"}}, "tool_use_id": "toolu_01"}}"#
        ));
        assert_eq!(ev.kind, Kind::ToolCall);
        assert_eq!(ev.source, SOURCE_CLAUDE_CODE);
        assert_eq!(ev.body.permission_mode.as_deref(), Some("auto"));
        assert_eq!(ev.body.hook_ppid, Some(4242));
        let Detail::ToolCall {
            argv,
            paths,
            tool_use_id,
            ..
        } = ev.body.detail
        else {
            panic!()
        };
        assert_eq!(argv.as_deref(), Some("npm test"));
        assert_eq!(paths, None);
        assert_eq!(tool_use_id, "toolu_01");
    }

    #[test]
    fn pre_tool_use_write_hoists_path() {
        let ev = transform(&format!(
            r#"{{{BASE}, "hook_event_name": "PreToolUse", "tool_name": "Write",
                 "tool_input": {{"file_path": "/p/a.rs", "content": "x"}}, "tool_use_id": "toolu_02"}}"#
        ));
        let Detail::ToolCall { argv, paths, .. } = ev.body.detail else {
            panic!()
        };
        assert_eq!(argv, None);
        assert_eq!(paths, Some(vec!["/p/a.rs".to_owned()]));
    }

    #[test]
    fn failure_is_tool_result_not_ok() {
        let ev = transform(&format!(
            r#"{{{BASE}, "hook_event_name": "PostToolUseFailure", "tool_name": "Bash",
                 "tool_input": {{"command": "npm test"}}, "tool_use_id": "toolu_03",
                 "error": "Exit code 1", "is_interrupt": false, "duration_ms": 7}}"#
        ));
        assert_eq!(ev.kind, Kind::ToolResult);
        let Detail::ToolResult {
            ok,
            tool_response,
            duration_ms,
            ..
        } = ev.body.detail
        else {
            panic!()
        };
        assert!(!ok);
        assert_eq!(tool_response, "Exit code 1");
        assert_eq!(duration_ms, Some(7));
    }

    #[test]
    fn session_start_source_is_renamed_to_reason() {
        let ev = transform(&format!(
            r#"{{{BASE}, "hook_event_name": "SessionStart", "source": "resume"}}"#
        ));
        assert_eq!(ev.kind, Kind::SessionStart);
        assert_eq!(
            ev.body.detail,
            Detail::SessionStart {
                reason: "resume".into()
            }
        );
    }

    #[test]
    fn unmodeled_kinds_keep_raw_payload() {
        let ev = transform(&format!(
            r#"{{{BASE}, "hook_event_name": "SubagentStop", "stop_hook_active": false,
                 "agent_id": "a1", "agent_type": "Explore"}}"#
        ));
        assert_eq!(ev.kind, Kind::Hook);
        assert_eq!(ev.body.agent_id.as_deref(), Some("a1"));
        let Detail::Hook { raw } = ev.body.detail else {
            panic!()
        };
        assert_eq!(raw["hook_event_name"], "SubagentStop");

        let ev = transform(&format!(
            r#"{{{BASE}, "hook_event_name": "Brand-New", "z": 1}}"#
        ));
        assert_eq!(ev.kind, Kind::Hook);
        assert_eq!(ev.body.hook_event_name, "Brand-New");
    }

    #[test]
    fn a_documented_event_with_a_bad_body_is_still_recorded() {
        // `PreCompact` is documented with a string `trigger`. Nothing here
        // reads it, so a payload that gets it wrong is recorded, not refused.
        let ev = transform(&format!(
            r#"{{{BASE}, "hook_event_name": "PreCompact", "trigger": 7}}"#
        ));
        assert_eq!(ev.kind, Kind::Hook);
        let Detail::Hook { raw } = ev.body.detail else {
            panic!()
        };
        assert_eq!(raw["trigger"], 7);
    }

    #[test]
    fn frame_has_deterministic_field_order_and_round_trips() {
        let ev = transform(&format!(
            r#"{{{BASE}, "hook_event_name": "UserPromptSubmit", "prompt": "hi"}}"#
        ));
        let line = serde_json::to_string(&ev).unwrap();
        assert!(
            line.starts_with(r#"{"v":0,"session_id":"abc123","seq":0,"ts":"#),
            "{line}"
        );
        assert!(line.contains(r#""kind":"prompt""#));
        assert!(line.contains(r#""text":"hi""#));
        assert!(!line.contains("hash"), "unsealed event has no hash member");
        let back: Event = serde_json::from_str(&line).unwrap();
        assert_eq!(back, ev);
    }

    #[test]
    fn seal_splices_a_recomputable_hash_as_the_last_member() {
        let mut ev = transform(&format!(
            r#"{{{BASE}, "hook_event_name": "UserPromptSubmit", "prompt": "hi"}}"#
        ));
        ev.prev = genesis_prev("abc123");
        let (line, hash) = ev.seal();

        assert!(line.ends_with(&format!(",\"hash\":\"{hash}\"}}\n")));
        assert_eq!(hash.len(), 64);

        // What verify will do: cut the suffix, hash the rest, compare.
        let (prefix, embedded) = split_sealed(line.as_bytes()).expect("sealed line");
        assert_eq!(embedded, hash);
        assert_eq!(hash_sealed_prefix(prefix).to_hex().as_str(), hash);
        // The hashed bytes -- prefix plus the brace seal() replaced -- are
        // exactly the unsealed serialization.
        let hashed = [prefix, b"}"].concat();
        assert_eq!(hashed, serde_json::to_string(&ev).unwrap().as_bytes());

        // The line reads back as the same event plus its hash.
        let back: Event = serde_json::from_str(&line).unwrap();
        assert_eq!(back.hash.as_deref(), Some(hash.as_str()));
        assert_eq!(back.prev, genesis_prev("abc123"));
    }

    #[test]
    fn split_sealed_rejects_unsealed_or_mangled_lines() {
        assert!(split_sealed(br#"{"v":0}"#).is_none());
        assert!(split_sealed(br#"{"v":0,"hash":"abc"}"#).is_none());
        assert!(split_sealed(b"").is_none());
        // 64 characters, but not all hex.
        let bad = format!(r#"{{"v":0,"hash":"{}"}}"#, "z".repeat(64));
        assert!(split_sealed(bad.as_bytes()).is_none());
        // The right length in the wrong member.
        let bad = format!(r#"{{"v":0,"nothash":"{}"}}"#, "a".repeat(64));
        assert!(split_sealed(bad.as_bytes()).is_none());
    }
}
