//! Built-in stdio MCP server (`nd7 mcp`) for F6 interactive permission
//! requests. Strictly blocking `std` I/O + `nd7-proto` (ADR-0003: zero `tokio`).

use std::{
    env,
    io::{self, BufRead, BufReader, Write},
    path::PathBuf,
    process::ExitCode,
};

use nd7_core::session;
use nd7_proto::{
    client::{ClientError, ControlClient},
    id::{BlockId, PermissionRequestId},
    methods::Capability,
    permissions::{
        PermissionKind, PermissionMyPermissionsParams, PermissionMyPermissionsResult,
        PermissionRequestParams, PermissionRequestView, PermissionScope, PermissionStatus,
        PermissionWaitParams,
    },
};
use serde_json::{Value, json};

const DEFAULT_PROTOCOL_VERSION: &str = "2024-11-05";
const DEFAULT_POLL_SLICE_MS: u64 = 15_000;

const WRITE_ACCESS_EXEC_NOTE: &str = "Note: This write grant applies to Bash commands executed via `nd7-exec` (not in-process file tools such as Write/Edit).";

fn poll_slice_ms() -> u64 {
    env::var("ND7_MCP_POLL_MS")
        .ok()
        .and_then(|v| v.parse::<u64>().ok())
        .filter(|&ms| ms >= 50)
        .unwrap_or(DEFAULT_POLL_SLICE_MS)
}

/// Entrypoint for `nd7 mcp`. Runs a JSON-RPC 2.0 MCP server over stdin/stdout.
pub fn cmd_mcp(mut args: impl Iterator<Item = String>) -> ExitCode {
    if let Some(arg) = args.next() {
        match arg.as_str() {
            "-h" | "--help" => {
                println!(
                    "usage: nd7 mcp\n\nRuns nd7's stdio MCP server for interactive F6 permission requests."
                );
                return ExitCode::SUCCESS;
            }
            other => {
                eprintln!("nd7 mcp: unexpected argument `{other}`");
                return ExitCode::from(2);
            }
        }
    }

    let stdin = io::stdin();
    let stdout = io::stdout();
    let mut reader = BufReader::new(stdin.lock());
    let mut writer = stdout.lock();
    if let Err(e) = serve_stdio(&mut reader, &mut writer) {
        eprintln!("nd7 mcp: {e}");
        return ExitCode::from(1);
    }
    ExitCode::SUCCESS
}

/// Serves newline-delimited JSON-RPC 2.0 MCP messages from `reader` to `writer`.
pub fn serve_stdio<R: BufRead, W: Write>(reader: &mut R, writer: &mut W) -> io::Result<()> {
    let mut line = String::new();
    loop {
        line.clear();
        let n = reader.read_line(&mut line)?;
        if n == 0 {
            break;
        }
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }

        let msg: Value = match serde_json::from_str(trimmed) {
            Ok(v) => v,
            Err(e) => {
                write_json_line(
                    writer,
                    &json!({
                        "jsonrpc": "2.0",
                        "id": Value::Null,
                        "error": { "code": -32700, "message": format!("parse error: {e}") }
                    }),
                )?;
                continue;
            }
        };

        let id = msg.get("id").cloned();
        let method = msg.get("method").and_then(Value::as_str).unwrap_or("");
        let params = msg.get("params").cloned().unwrap_or_else(|| json!({}));

        // Notifications have no `id` and expect no reply.
        let Some(req_id) = id else {
            continue;
        };

        let response = match method {
            "initialize" => {
                let proto = params
                    .get("protocolVersion")
                    .and_then(Value::as_str)
                    .unwrap_or(DEFAULT_PROTOCOL_VERSION);
                json!({
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {
                        "protocolVersion": proto,
                        "capabilities": {
                            "tools": {}
                        },
                        "serverInfo": {
                            "name": "nd7",
                            "version": env!("CARGO_PKG_VERSION")
                        }
                    }
                })
            }
            "ping" => json!({
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {}
            }),
            "tools/list" => json!({
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {
                    "tools": tool_definitions()
                }
            }),
            "tools/call" => {
                let tool_result = handle_tool_call(&params, writer)?;
                json!({
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": tool_result
                })
            }
            other => json!({
                "jsonrpc": "2.0",
                "id": req_id,
                "error": {
                    "code": -32601,
                    "message": format!("method not found: {other}")
                }
            }),
        };

        write_json_line(writer, &response)?;
    }
    Ok(())
}

fn write_json_line<W: Write>(writer: &mut W, value: &Value) -> io::Result<()> {
    let encoded = serde_json::to_string(value).map_err(io::Error::other)?;
    writer.write_all(encoded.as_bytes())?;
    writer.write_all(b"\n")?;
    writer.flush()
}

fn emit_progress<W: Write>(
    writer: &mut W,
    progress_token: Option<&Value>,
    progress: u64,
    message: &str,
) -> io::Result<()> {
    let Some(token) = progress_token else {
        return Ok(());
    };
    write_json_line(
        writer,
        &json!({
            "jsonrpc": "2.0",
            "method": "notifications/progress",
            "params": {
                "progressToken": token,
                "progress": progress,
                "message": message,
            }
        }),
    )
}

fn tool_definitions() -> Value {
    json!([
        {
            "name": "request_write_access",
            "description": "Request user approval for temporary or session-scoped filesystem write access under a path. Approved write grants apply to Bash commands executed via nd7-exec (not in-process file tools).",
            "inputSchema": {
                "type": "object",
                "required": ["path", "reason"],
                "properties": {
                    "path": { "type": "string", "description": "Filesystem path to request write access for." },
                    "reason": { "type": "string", "description": "Short explanation shown to the user." },
                    "scope": {
                        "type": "string",
                        "enum": ["once", "ttl", "session"],
                        "default": "once",
                        "description": "Grant lifetime: once (single nd7-exec command), ttl (time-limited), or session."
                    },
                    "ttl_seconds": {
                        "type": "integer",
                        "minimum": 1,
                        "maximum": 86400,
                        "description": "Required when scope is `ttl`."
                    }
                }
            }
        },
        {
            "name": "request_block_access",
            "description": "Request user approval for cross-block capabilities (read, input, lifecycle) on another multiplexer block.",
            "inputSchema": {
                "type": "object",
                "required": ["target_block", "capabilities", "reason", "scope"],
                "properties": {
                    "target_block": { "type": "string", "description": "Target block:<uuid> ID." },
                    "capabilities": {
                        "type": "array",
                        "items": { "type": "string", "enum": ["read", "input", "lifecycle"] },
                        "minItems": 1
                    },
                    "reason": { "type": "string", "description": "Short explanation shown to the user." },
                    "scope": {
                        "type": "string",
                        "enum": ["once", "ttl", "session"]
                    },
                    "ttl_seconds": {
                        "type": "integer",
                        "minimum": 1,
                        "maximum": 86400
                    }
                }
            }
        },
        {
            "name": "request_open_url",
            "description": "Request user approval to open an http:// or https:// URL in the host browser.",
            "inputSchema": {
                "type": "object",
                "required": ["url", "reason"],
                "properties": {
                    "url": { "type": "string", "description": "http:// or https:// URL to open." },
                    "reason": { "type": "string", "description": "Short explanation shown to the user." }
                }
            }
        },
        {
            "name": "wait_for_permission",
            "description": "Re-attach and wait for an existing pending permission request without creating a duplicate prompt.",
            "inputSchema": {
                "type": "object",
                "required": ["request_id"],
                "properties": {
                    "request_id": { "type": "string", "description": "Existing req:<uuid> identifier." }
                }
            }
        },
        {
            "name": "my_permissions",
            "description": "Inspect this block's currently active write roots, block capability grants, and pending permission requests.",
            "inputSchema": {
                "type": "object",
                "properties": {}
            }
        }
    ])
}

fn tool_error(msg: impl Into<String>) -> Value {
    json!({
        "isError": true,
        "content": [{ "type": "text", "text": msg.into() }]
    })
}

fn tool_ok(text: impl Into<String>) -> Value {
    json!({
        "isError": false,
        "content": [{ "type": "text", "text": text.into() }]
    })
}

fn connect_block_client() -> Result<ControlClient, String> {
    let block = env::var("ND7_BLOCK").ok().filter(|s| !s.is_empty());
    let token = env::var("ND7_TOKEN").ok().filter(|s| !s.is_empty());
    let (Some(_block), Some(token)) = (block, token) else {
        return Err(
            "not running inside an aimd block (ND7_BLOCK and ND7_TOKEN must be set)".to_owned(),
        );
    };
    let sock = match env::var_os("ND7_SERVER") {
        Some(p) if !p.is_empty() => PathBuf::from(p),
        _ => session::run_dir()
            .map_err(|e| format!("failed to resolve nd7 run dir: {e}"))?
            .join("aimd.sock"),
    };
    ControlClient::connect(&sock, Some(token)).map_err(|e| format_client_error(&e))
}

fn format_client_error(err: &ClientError) -> String {
    match err {
        ClientError::Rpc(e) => format!("{}: {}", e.code.as_str(), e.message),
        other => other.to_string(),
    }
}

fn parse_scope(args: &Value, default_once: bool) -> Result<PermissionScope, String> {
    let scope_str = match args.get("scope").and_then(Value::as_str) {
        Some(s) => s,
        None if default_once => "once",
        None => return Err("missing required argument `scope`".to_owned()),
    };
    match scope_str {
        "once" => Ok(PermissionScope::Once),
        "session" => Ok(PermissionScope::Session),
        "ttl" => {
            let secs = args
                .get("ttl_seconds")
                .and_then(Value::as_u64)
                .ok_or_else(|| {
                    "`ttl_seconds` (integer >= 1) is required when scope is `ttl`".to_owned()
                })?;
            if secs == 0 {
                return Err("`ttl_seconds` must be >= 1".to_owned());
            }
            Ok(PermissionScope::Ttl { ttl_seconds: secs })
        }
        other => Err(format!(
            "invalid scope `{other}` (expected `once`, `ttl`, or `session`)"
        )),
    }
}

fn handle_tool_call<W: Write>(params: &Value, writer: &mut W) -> io::Result<Value> {
    let name = params.get("name").and_then(Value::as_str).unwrap_or("");
    let args = params
        .get("arguments")
        .cloned()
        .unwrap_or_else(|| json!({}));
    let progress_token = params
        .get("_meta")
        .and_then(|m| m.get("progressToken"))
        .cloned();

    let mut client = match connect_block_client() {
        Ok(c) => c,
        Err(msg) => return Ok(tool_error(msg)),
    };

    match name {
        "request_write_access" => {
            let Some(path) = args.get("path").and_then(Value::as_str) else {
                return Ok(tool_error("missing required argument `path`"));
            };
            let Some(reason) = args.get("reason").and_then(Value::as_str) else {
                return Ok(tool_error("missing required argument `reason`"));
            };
            let scope = match parse_scope(&args, true) {
                Ok(s) => s,
                Err(e) => return Ok(tool_error(e)),
            };
            request_and_wait(
                &mut client,
                PermissionKind::WriteAccess {
                    path: path.to_owned(),
                },
                scope,
                reason.to_owned(),
                progress_token.as_ref(),
                writer,
            )
        }
        "request_block_access" => {
            let Some(target_str) = args.get("target_block").and_then(Value::as_str) else {
                return Ok(tool_error("missing required argument `target_block`"));
            };
            let target_block: BlockId = match target_str.parse() {
                Ok(b) => b,
                Err(e) => return Ok(tool_error(format!("invalid `target_block`: {e}"))),
            };
            let Some(cap_arr) = args.get("capabilities").and_then(Value::as_array) else {
                return Ok(tool_error("missing required argument `capabilities`"));
            };
            let mut capabilities = Vec::with_capacity(cap_arr.len());
            for item in cap_arr {
                let Some(s) = item.as_str() else {
                    return Ok(tool_error("capabilities must be strings"));
                };
                match s.parse::<Capability>() {
                    Ok(c) => capabilities.push(c),
                    Err(e) => return Ok(tool_error(e)),
                }
            }
            let Some(reason) = args.get("reason").and_then(Value::as_str) else {
                return Ok(tool_error("missing required argument `reason`"));
            };
            let scope = match parse_scope(&args, false) {
                Ok(s) => s,
                Err(e) => return Ok(tool_error(e)),
            };
            request_and_wait(
                &mut client,
                PermissionKind::BlockAccess {
                    target_block,
                    capabilities,
                },
                scope,
                reason.to_owned(),
                progress_token.as_ref(),
                writer,
            )
        }
        "request_open_url" => {
            let Some(url) = args.get("url").and_then(Value::as_str) else {
                return Ok(tool_error("missing required argument `url`"));
            };
            let Some(reason) = args.get("reason").and_then(Value::as_str) else {
                return Ok(tool_error("missing required argument `reason`"));
            };
            request_and_wait(
                &mut client,
                PermissionKind::OpenUrl {
                    url: url.to_owned(),
                },
                PermissionScope::Once,
                reason.to_owned(),
                progress_token.as_ref(),
                writer,
            )
        }
        "wait_for_permission" => {
            let Some(req_str) = args.get("request_id").and_then(Value::as_str) else {
                return Ok(tool_error("missing required argument `request_id`"));
            };
            let request_id: PermissionRequestId = match req_str.parse() {
                Ok(id) => id,
                Err(e) => return Ok(tool_error(format!("invalid `request_id`: {e}"))),
            };
            wait_loop(&mut client, request_id, progress_token.as_ref(), writer)
        }
        "my_permissions" => {
            match client.call::<_, PermissionMyPermissionsResult>(
                "permission.my_permissions",
                &PermissionMyPermissionsParams { block: None },
            ) {
                Ok(res) => Ok(tool_ok(
                    serde_json::to_string_pretty(&res).unwrap_or_else(|_| "{}".to_owned()),
                )),
                Err(e) => Ok(tool_error(format_client_error(&e))),
            }
        }
        other => Ok(tool_error(format!("unknown MCP tool `{other}`"))),
    }
}

fn request_and_wait<W: Write>(
    client: &mut ControlClient,
    kind: PermissionKind,
    scope: PermissionScope,
    reason: String,
    progress_token: Option<&Value>,
    writer: &mut W,
) -> io::Result<Value> {
    let slice_ms = poll_slice_ms();
    let initial = match client.call::<_, PermissionRequestView>(
        "permission.request",
        &PermissionRequestParams {
            block: None,
            kind,
            scope,
            reason,
            wait: true,
            timeout_seconds: None,
            wait_ms: Some(slice_ms),
        },
    ) {
        Ok(v) => v,
        Err(e) => return Ok(tool_error(format_client_error(&e))),
    };

    if initial.status.is_terminal() {
        return Ok(format_permission_outcome(&initial));
    }
    wait_loop_from(client, initial, progress_token, writer)
}

fn wait_loop<W: Write>(
    client: &mut ControlClient,
    request_id: PermissionRequestId,
    progress_token: Option<&Value>,
    writer: &mut W,
) -> io::Result<Value> {
    let slice_ms = poll_slice_ms();
    let first = match client.call::<_, PermissionRequestView>(
        "permission.wait",
        &PermissionWaitParams {
            request_id,
            wait_ms: Some(slice_ms),
        },
    ) {
        Ok(v) => v,
        Err(e) => return Ok(tool_error(format_client_error(&e))),
    };
    if first.status.is_terminal() {
        return Ok(format_permission_outcome(&first));
    }
    wait_loop_from(client, first, progress_token, writer)
}

fn wait_loop_from<W: Write>(
    client: &mut ControlClient,
    mut view: PermissionRequestView,
    progress_token: Option<&Value>,
    writer: &mut W,
) -> io::Result<Value> {
    let slice_ms = poll_slice_ms();
    let mut tick = 0u64;
    while view.status == PermissionStatus::Pending {
        tick += 1;
        emit_progress(
            writer,
            progress_token,
            tick,
            &format!("Waiting for approval of {}...", view.request_id),
        )?;
        match client.call::<_, PermissionRequestView>(
            "permission.wait",
            &PermissionWaitParams {
                request_id: view.request_id,
                wait_ms: Some(slice_ms),
            },
        ) {
            Ok(next) => view = next,
            Err(e) => return Ok(tool_error(format_client_error(&e))),
        }
    }
    Ok(format_permission_outcome(&view))
}

fn format_permission_outcome(view: &PermissionRequestView) -> Value {
    let mut payload = serde_json::to_value(view).unwrap_or_else(|_| json!({}));
    let is_approved_write = view.status == PermissionStatus::Approved
        && matches!(view.kind, PermissionKind::WriteAccess { .. });
    if is_approved_write && let Some(obj) = payload.as_object_mut() {
        obj.insert(
            "execution_note".to_owned(),
            Value::String(WRITE_ACCESS_EXEC_NOTE.to_owned()),
        );
    }
    let json_text = serde_json::to_string_pretty(&payload).unwrap_or_else(|_| "{}".to_owned());
    let text = if is_approved_write {
        format!("{WRITE_ACCESS_EXEC_NOTE}\n\n{json_text}")
    } else {
        json_text
    };
    tool_ok(text)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mcp_stdio_handles_initialize_tools_list_and_outside_block_error() {
        let input = concat!(
            r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05"}}"#,
            "\n",
            r#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
            "\n",
            r#"{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}"#,
            "\n",
            r#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"my_permissions","arguments":{}}}"#,
            "\n",
        );

        let mut reader = io::Cursor::new(input.as_bytes());
        let mut out = Vec::new();
        // Ensure ND7_BLOCK/ND7_TOKEN are absent for this unit test unless inherited.
        let had_block = env::var_os("ND7_BLOCK").is_some();
        serve_stdio(&mut reader, &mut out).unwrap();

        let lines: Vec<Value> = String::from_utf8(out)
            .unwrap()
            .lines()
            .map(|l| serde_json::from_str(l).unwrap())
            .collect();
        // Notification produced no response, so exactly 3 responses.
        assert_eq!(lines.len(), 3);
        assert_eq!(lines[0]["id"], 1);
        assert_eq!(lines[0]["result"]["serverInfo"]["name"], "nd7");

        assert_eq!(lines[1]["id"], 2);
        let tools = lines[1]["result"]["tools"].as_array().unwrap();
        let names: Vec<&str> = tools.iter().map(|t| t["name"].as_str().unwrap()).collect();
        assert_eq!(
            names,
            [
                "request_write_access",
                "request_block_access",
                "request_open_url",
                "wait_for_permission",
                "my_permissions",
            ]
        );

        assert_eq!(lines[2]["id"], 3);
        if !had_block {
            assert_eq!(lines[2]["result"]["isError"], true);
            assert!(
                lines[2]["result"]["content"][0]["text"]
                    .as_str()
                    .unwrap()
                    .contains("ND7_BLOCK")
            );
        }
    }
}
