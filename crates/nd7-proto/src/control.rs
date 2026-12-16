//! Length-prefixed (`u32` big-endian) UTF-8 JSON control-plane framing.

use std::io::{self, IoSlice, Read, Write};

use schemars::JsonSchema;
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use serde_json::Value;

/// Maximum allowed control frame payload size (16 MiB).
pub const MAX_CONTROL_FRAME_BYTES: usize = 16 * 1024 * 1024;

/// Stable machine-readable RPC error codes.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum ErrorCode {
    InvalidParams,
    MethodNotFound,
    NotFound,
    Ambiguous,
    PermissionDenied,
    LimitExceeded,
    Timeout,
    Internal,
}

impl ErrorCode {
    pub const fn as_str(self) -> &'static str {
        match self {
            ErrorCode::InvalidParams => "invalid_params",
            ErrorCode::MethodNotFound => "method_not_found",
            ErrorCode::NotFound => "not_found",
            ErrorCode::Ambiguous => "ambiguous",
            ErrorCode::PermissionDenied => "permission_denied",
            ErrorCode::LimitExceeded => "limit_exceeded",
            ErrorCode::Timeout => "timeout",
            ErrorCode::Internal => "internal",
        }
    }
}

/// Control-plane request frame.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct Request {
    #[serde(default)]
    pub id: u64,
    pub method: String,
    #[serde(default = "default_empty_object")]
    pub params: Value,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub token: Option<String>,
    /// Optional target remote host alias or SSH target routed by local `aimd`.
    /// Strictly restricted to `Principal::Owner`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub host: Option<String>,
}

fn default_empty_object() -> Value {
    Value::Object(serde_json::Map::new())
}

/// Structured error returned inside a [`Response`].
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct RpcError {
    pub code: ErrorCode,
    pub message: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub details: Option<Value>,
}

impl RpcError {
    pub fn new(code: ErrorCode, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
            details: None,
        }
    }

    pub fn with_details(mut self, details: Value) -> Self {
        self.details = Some(details);
        self
    }
}

impl std::fmt::Display for RpcError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}: {}", self.code.as_str(), self.message)
    }
}

impl std::error::Error for RpcError {}

/// Control-plane response frame.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct Response {
    pub id: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub result: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<RpcError>,
}

impl Response {
    pub fn ok(id: u64, result: Value) -> Self {
        Self {
            id,
            result: Some(result),
            error: None,
        }
    }

    pub fn err(id: u64, error: RpcError) -> Self {
        Self {
            id,
            result: None,
            error: Some(error),
        }
    }
}

/// Server-pushed event frame with a gapless monotonic sequence number.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct EventFrame {
    pub seq: u64,
    pub event: String,
    pub payload: Value,
}

/// Any message emitted by `nd7d` on a control connection.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(untagged)]
pub enum ServerMessage {
    Response(Response),
    Event(EventFrame),
}

/// Encodes `msg` as a 4-byte big-endian length prefix followed by UTF-8 JSON
/// and writes it in a single vectored write loop.
pub fn write_control_frame<W: Write, T: Serialize>(w: &mut W, msg: &T) -> io::Result<()> {
    let payload = serde_json::to_vec(msg).map_err(io::Error::other)?;
    write_control_bytes(w, &payload)
}

/// Writes an already-serialized JSON payload with a 4-byte big-endian length prefix.
pub fn write_control_bytes<W: Write>(w: &mut W, payload: &[u8]) -> io::Result<()> {
    if payload.len() > MAX_CONTROL_FRAME_BYTES {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!(
                "control frame size {} exceeds max {MAX_CONTROL_FRAME_BYTES}",
                payload.len()
            ),
        ));
    }
    let header = (payload.len() as u32).to_be_bytes();
    write_all_vectored(w, &header, payload)
}

/// Reads one length-prefixed UTF-8 JSON control frame into `buf` (reusing allocation).
pub fn read_control_bytes<R: Read>(r: &mut R, buf: &mut Vec<u8>) -> io::Result<()> {
    let mut header = [0u8; 4];
    r.read_exact(&mut header)?;
    let len = u32::from_be_bytes(header) as usize;
    if len > MAX_CONTROL_FRAME_BYTES {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("control frame size {len} exceeds max {MAX_CONTROL_FRAME_BYTES}"),
        ));
    }
    buf.clear();
    buf.reserve(len.min(64 * 1024));
    if len > 0 {
        r.by_ref().take(len as u64).read_to_end(buf)?;
        if buf.len() < len {
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                format!(
                    "truncated control frame: expected {len} bytes, got {}",
                    buf.len()
                ),
            ));
        }
    }
    Ok(())
}

/// Reads and deserializes one length-prefixed UTF-8 JSON control frame.
pub fn read_control_frame<R: Read, T: DeserializeOwned>(r: &mut R) -> io::Result<T> {
    let mut buf = Vec::new();
    read_control_bytes(r, &mut buf)?;
    serde_json::from_slice(&buf).map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))
}

/// Writes `head` and `body` using vectored I/O without concatenating them.
pub(crate) fn write_all_vectored<W: Write>(
    w: &mut W,
    mut head: &[u8],
    mut body: &[u8],
) -> io::Result<()> {
    while !head.is_empty() || !body.is_empty() {
        let res = if head.is_empty() {
            w.write(body)
        } else if body.is_empty() {
            w.write(head)
        } else {
            let slices = [IoSlice::new(head), IoSlice::new(body)];
            w.write_vectored(&slices)
        };
        let written = match res {
            Ok(n) => n,
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(e),
        };
        if written == 0 {
            return Err(io::Error::new(
                io::ErrorKind::WriteZero,
                "failed to write framed bytes",
            ));
        }
        if written >= head.len() {
            let rem = written - head.len();
            head = &[];
            body = body.get(rem..).ok_or_else(|| {
                io::Error::other(format!(
                    "writer reported {written} bytes written, exceeding remaining buffer"
                ))
            })?;
        } else {
            head = &head[written..];
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn control_frame_round_trips() {
        let req = Request {
            id: 42,
            method: "server.version".to_owned(),
            params: json!({}),
            token: None,
            host: None,
        };
        let mut wire = Vec::new();
        write_control_frame(&mut wire, &req).unwrap();

        let len = u32::from_be_bytes(wire[..4].try_into().unwrap()) as usize;
        assert_eq!(len, wire.len() - 4);
        // `host: None` must be omitted from JSON wire bytes for backward compat.
        assert!(!String::from_utf8_lossy(&wire[4..]).contains("\"host\""));

        let decoded: Request = read_control_frame(&mut &wire[..]).unwrap();
        assert_eq!(decoded, req);

        let routed = Request {
            id: 43,
            method: "session.list".to_owned(),
            params: json!({}),
            token: None,
            host: Some("gpu1".to_owned()),
        };
        let mut routed_wire = Vec::new();
        write_control_frame(&mut routed_wire, &routed).unwrap();
        let decoded_routed: Request = read_control_frame(&mut &routed_wire[..]).unwrap();
        assert_eq!(decoded_routed, routed);
    }

    #[test]
    fn server_message_distinguishes_response_and_event() {
        let resp = Response::ok(1, json!({"ok": true}));
        let ev = EventFrame {
            seq: 7,
            event: "session.created".to_owned(),
            payload: json!({"id": "session:test"}),
        };

        let mut wire = Vec::new();
        write_control_frame(&mut wire, &resp).unwrap();
        write_control_frame(&mut wire, &ev).unwrap();

        let mut cursor = &wire[..];
        let m1: ServerMessage = read_control_frame(&mut cursor).unwrap();
        let m2: ServerMessage = read_control_frame(&mut cursor).unwrap();
        assert_eq!(m1, ServerMessage::Response(resp));
        assert_eq!(m2, ServerMessage::Event(ev));
    }
}
