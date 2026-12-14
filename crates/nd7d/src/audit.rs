//! Hash-chained BLAKE3 server audit log (`source: server:nd7d`) backed by
//! `nd7_core::session_log::SessionLog`.

use std::{path::Path, sync::Mutex};

use nd7_core::{
    hook::{
        Invocation,
        event::{Kind, ServerBody, ServerEvent},
    },
    session_log::SessionLog,
};
use nd7_proto::{
    id::{BlockId, SessionId},
    methods::{Capability, InputPart},
};
use serde_json::{Map, Value, json};

use crate::state::Principal;

/// Per-daemon hash-chained audit log under session ID `nd7d-<uuidv7>`.
pub struct AuditLog {
    session_id: String,
    log: Mutex<SessionLog>,
}

impl AuditLog {
    /// Opens a fresh server audit log under `state_root/sessions/nd7d-<uuidv7>/`.
    pub fn open_in(state_root: &Path) -> Result<Self, String> {
        let session_id = format!("nd7d-{}", SessionId::new_v7().uuid_string());
        let log = SessionLog::open_in(state_root, &session_id)
            .map_err(|e| format!("open audit log {session_id}: {e}"))?;
        Ok(Self {
            session_id,
            log: Mutex::new(log),
        })
    }

    /// Returns this server instance's audit session ID (`nd7d-<uuidv7>`).
    pub fn session_id(&self) -> &str {
        &self.session_id
    }

    fn append(&self, kind: Kind, body: ServerBody) {
        let event = ServerEvent::new(self.session_id.clone(), Invocation::now(), kind, body);
        let guard = self.log.lock().expect("audit log lock poisoned");
        if let Err(e) = guard.append_server_event(event) {
            eprintln!("nd7d: audit log append failed: {e}");
        }
    }

    /// Records every control RPC call and `data.attach` handshake with any
    /// `token` parameter fields redacted.
    pub fn record_api_call(
        &self,
        principal: Option<Principal>,
        method: &str,
        params: &Value,
        result_code: &str,
    ) {
        self.append(
            Kind::ApiCall,
            ServerBody::ApiCall {
                principal: principal_json(principal),
                method: method.to_owned(),
                params: redact_tokens(params),
                result_code: result_code.to_owned(),
            },
        );
    }

    /// Records API-injected input (`block.input`) verbatim. Interactive human
    /// keystrokes arriving over the binary data plane (`0x02`) are never logged here.
    pub fn record_input(&self, principal: Principal, block: BlockId, parts: &[InputPart]) {
        self.append(
            Kind::Input,
            ServerBody::Input {
                block: block.to_string(),
                principal: principal_json(Some(principal)),
                parts: serde_json::to_value(parts).unwrap_or(Value::Array(Vec::new())),
            },
        );
    }

    /// Records every spawned block process with its policy hash and sandbox flag.
    pub fn record_spawn(
        &self,
        block: BlockId,
        creator: Option<BlockId>,
        argv: &[String],
        cwd: &str,
        policy_hash: &str,
        sandboxed: bool,
    ) {
        self.append(
            Kind::Spawn,
            ServerBody::Spawn {
                block: block.to_string(),
                creator: creator.map(|c| c.to_string()),
                argv: argv.to_vec(),
                cwd: cwd.to_owned(),
                policy_hash: policy_hash.to_owned(),
                sandboxed,
            },
        );
    }

    /// Records `grant.add` / `grant.remove` capability changes.
    pub fn record_grant_change(
        &self,
        verb: &str,
        target_block: BlockId,
        grantee_block: BlockId,
        capabilities: &[Capability],
    ) {
        self.append(
            Kind::GrantChange,
            ServerBody::GrantChange {
                verb: verb.to_owned(),
                target_block: target_block.to_string(),
                grantee_block: grantee_block.to_string(),
                capabilities: capabilities.iter().map(|c| c.as_str().to_owned()).collect(),
            },
        );
    }
}

fn principal_json(principal: Option<Principal>) -> Value {
    match principal {
        Some(p) => serde_json::to_value(p.to_info()).unwrap_or_else(|_| json!({"kind": "unknown"})),
        None => json!({"kind": "unauthenticated"}),
    }
}

/// Recursively clones `value`, redacting any object member named `token`
/// (case-insensitive) so secrets never land in the audit log.
pub fn redact_tokens(value: &Value) -> Value {
    match value {
        Value::Object(map) => {
            let mut out = Map::with_capacity(map.len());
            for (k, v) in map {
                if k.eq_ignore_ascii_case("token") {
                    out.insert(k.clone(), Value::String("[REDACTED]".to_owned()));
                } else {
                    out.insert(k.clone(), redact_tokens(v));
                }
            }
            Value::Object(out)
        }
        Value::Array(items) => Value::Array(items.iter().map(redact_tokens).collect()),
        other => other.clone(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn redacts_nested_token_fields() {
        let input = json!({
            "block": "block:123",
            "token": "secret-hex",
            "nested": { "Token": "also-secret", "keep": "ok" },
            "arr": [ { "token": "arr-secret" } ]
        });
        let redacted = redact_tokens(&input);
        assert_eq!(redacted["token"], "[REDACTED]");
        assert_eq!(redacted["nested"]["Token"], "[REDACTED]");
        assert_eq!(redacted["nested"]["keep"], "ok");
        assert_eq!(redacted["arr"][0]["token"], "[REDACTED]");
        assert_eq!(redacted["block"], "block:123");
    }
}
