//! Frozen SHA-256 contract test for `help.all` JSON Schemas and forward-compat
//! deserialization tests for wire types.

use std::{collections::BTreeMap, env, fs, path::PathBuf};

use nd7_proto::{
    id::{BlockId, SessionId, WindowId},
    layout::{AgentAttentionState, BlockView, SessionView, WindowView},
    methods::all_method_docs,
    permissions::{
        PermissionChannel, PermissionDecision, PermissionKind, PermissionScope, PermissionStatus,
    },
};
use serde_json::{Map, Value, json};
use sha2::{Digest, Sha256};

fn fixture_path() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/method-shapes-v1.json")
}

/// Recursively sorts every JSON object's keys so SHA-256 digests are 100% deterministic.
fn canonicalize(val: &Value) -> Value {
    match val {
        Value::Object(map) => {
            let mut sorted: Vec<(&String, &Value)> = map.iter().collect();
            sorted.sort_by(|a, b| a.0.cmp(b.0));
            let mut out = Map::new();
            for (k, v) in sorted {
                out.insert(k.clone(), canonicalize(v));
            }
            Value::Object(out)
        }
        Value::Array(arr) => Value::Array(arr.iter().map(canonicalize).collect()),
        other => other.clone(),
    }
}

fn sha256_hex(bytes: &[u8]) -> String {
    let digest = Sha256::digest(bytes);
    let mut out = String::with_capacity(64);
    for b in digest {
        out.push_str(&format!("{b:02x}"));
    }
    out
}

fn current_method_hashes() -> BTreeMap<String, String> {
    let mut hashes = BTreeMap::new();
    for doc in all_method_docs() {
        let shape = canonicalize(&json!({
            "name": doc.name,
            "params_schema": doc.params_schema,
            "result_schema": doc.result_schema,
        }));
        let bytes = serde_json::to_vec(&shape).expect("canonical JSON serializes");
        hashes.insert(doc.name, sha256_hex(&bytes));
    }
    hashes
}

#[test]
fn help_all_schema_hashes_match_frozen_v1_fixture() {
    let actual = current_method_hashes();
    let path = fixture_path();

    if env::var("UPDATE_SCHEMA_FIXTURES").as_deref() == Ok("1") {
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).unwrap();
        }
        let body = format!("{}\n", serde_json::to_string_pretty(&actual).unwrap());
        fs::write(&path, body).unwrap();
        return;
    }

    let raw = fs::read_to_string(&path).unwrap_or_else(|e| {
        panic!(
            "missing frozen schema fixture {}: {e}\nrun `UPDATE_SCHEMA_FIXTURES=1 cargo test -p nd7-proto --test schema_contract`",
            path.display()
        )
    });
    let expected: BTreeMap<String, String> =
        serde_json::from_str(&raw).expect("valid fixture JSON");

    if actual != expected {
        let mut diffs = Vec::new();
        for (name, hash) in &actual {
            match expected.get(name) {
                None => diffs.push(format!("  + added method `{name}` ({hash})")),
                Some(old) if old != hash => {
                    diffs.push(format!("  ~ changed method `{name}`: {old} -> {hash}"));
                }
                _ => {}
            }
        }
        for name in expected.keys() {
            if !actual.contains_key(name) {
                diffs.push(format!("  - removed method `{name}`"));
            }
        }
        panic!(
            "help.all JSON Schema contract drifted from {}:\n{}\n\
             If this wire-schema change is intentional, run:\n\
             UPDATE_SCHEMA_FIXTURES=1 cargo test -p nd7-proto --test schema_contract",
            path.display(),
            diffs.join("\n")
        );
    }
}

#[test]
fn forward_compat_serde_other_and_default_attention_fields() {
    let sid = SessionId::new_v7();
    let wid = WindowId::new_v7();
    let bid = BlockId::new_v7();

    // Unknown future attention state string deserializes cleanly to Unknown via #[serde(other)].
    let block_future = json!({
        "id": bid,
        "cwd": "/tmp",
        "argv": ["/bin/sh"],
        "alive": true,
        "sandboxed": true,
        "cols": 80,
        "rows": 24,
        "attention_state": "awaiting_human_review_v2"
    });
    let parsed_block: BlockView = serde_json::from_value(block_future).unwrap();
    assert_eq!(parsed_block.attention_state, AgentAttentionState::Unknown);
    assert_eq!(parsed_block.state_change_seq, 0);
    assert_eq!(parsed_block.completion_seq, 0);

    // Older server payloads omitting attention fields deserialize cleanly with defaults.
    let session_legacy = json!({
        "id": sid,
        "revision": 3,
        "active_window": wid,
        "windows": [{
            "id": wid,
            "index": 0,
            "layout": { "kind": "leaf", "block": bid },
            "focused_block": bid,
            "blocks": [{
                "id": bid,
                "cwd": "/tmp",
                "argv": ["/bin/sh"],
                "alive": true,
                "sandboxed": true,
                "cols": 80,
                "rows": 24
            }]
        }]
    });
    let parsed_sess: SessionView = serde_json::from_value(session_legacy).unwrap();
    assert_eq!(parsed_sess.attention_state, AgentAttentionState::Unknown);
    assert_eq!(parsed_sess.completion_seq, 0);
    let parsed_win: &WindowView = &parsed_sess.windows[0];
    assert_eq!(parsed_win.attention_state, AgentAttentionState::Unknown);
    assert_eq!(parsed_win.completion_seq, 0);

    // Future F6 permission enum variants deserialize cleanly to Unknown via #[serde(other)].
    assert_eq!(
        serde_json::from_value::<PermissionKind>(json!({"type": "network_egress_v2"})).unwrap(),
        PermissionKind::Unknown
    );
    assert_eq!(
        serde_json::from_value::<PermissionScope>(json!({"type": "until_restart_v2"})).unwrap(),
        PermissionScope::Unknown
    );
    assert_eq!(
        serde_json::from_value::<PermissionDecision>(json!("escalated_v2")).unwrap(),
        PermissionDecision::Unknown
    );
    assert_eq!(
        serde_json::from_value::<PermissionStatus>(json!("queued_v2")).unwrap(),
        PermissionStatus::Unknown
    );
    assert_eq!(
        serde_json::from_value::<PermissionChannel>(json!("watch_os_v2")).unwrap(),
        PermissionChannel::Unknown
    );
}
