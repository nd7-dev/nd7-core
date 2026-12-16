//! Synchronous blocking Unix-socket client for `aimd` control and data planes.

use std::{fmt, io, os::unix::net::UnixStream, path::Path, time::Duration};

use serde::{Serialize, de::DeserializeOwned};
use serde_json::Value;

use crate::{
    control::{
        ErrorCode, EventFrame, Request, Response, RpcError, ServerMessage, read_control_frame,
        write_control_frame,
    },
    data::{
        FRAME_INPUT, FRAME_RESIZE, FRAME_VT_SNAPSHOT, ResizePayload, read_data_frame,
        write_data_frame,
    },
    id::BlockId,
    methods::DataAttachParams,
};

/// Errors produced by [`ControlClient`] or [`DataClient`].
#[derive(Debug)]
pub enum ClientError {
    /// Socket does not exist or daemon refused the connection.
    Unreachable(io::Error),
    /// Kernel (`EPERM` / `EACCES`) or daemon denied access.
    PermissionDenied(String),
    /// Structured RPC error returned by `aimd`.
    Rpc(RpcError),
    /// Transport or serialization error.
    Io(io::Error),
}

impl ClientError {
    /// Maps the error to the F3 CLI exit code convention (`1`, `3`, `4`, `5`).
    pub fn exit_code(&self) -> u8 {
        match self {
            ClientError::Unreachable(_) => 4,
            ClientError::PermissionDenied(_) => 5,
            ClientError::Rpc(err) => match err.code {
                ErrorCode::NotFound | ErrorCode::Ambiguous => 3,
                ErrorCode::PermissionDenied => 5,
                ErrorCode::InvalidParams | ErrorCode::MethodNotFound => 2,
                ErrorCode::LimitExceeded | ErrorCode::Timeout | ErrorCode::Internal => 1,
            },
            ClientError::Io(_) => 1,
        }
    }
}

impl fmt::Display for ClientError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            ClientError::Unreachable(e) => write!(f, "aimd unreachable: {e}"),
            ClientError::PermissionDenied(msg) => write!(f, "permission denied: {msg}"),
            ClientError::Rpc(err) => write!(f, "{err}"),
            ClientError::Io(e) => write!(f, "protocol I/O error: {e}"),
        }
    }
}

impl std::error::Error for ClientError {}

fn connect_unix(path: &Path) -> Result<UnixStream, ClientError> {
    UnixStream::connect(path).map_err(|e| match e.kind() {
        io::ErrorKind::PermissionDenied => {
            ClientError::PermissionDenied(format!("cannot connect to {} ({e})", path.display()))
        }
        io::ErrorKind::NotFound | io::ErrorKind::ConnectionRefused => ClientError::Unreachable(e),
        _ => match e.raw_os_error() {
            Some(code) if code == 1 || code == 13 => {
                ClientError::PermissionDenied(format!("cannot connect to {} ({e})", path.display()))
            }
            _ => ClientError::Unreachable(e),
        },
    })
}

/// Blocking control-plane client speaking length-prefixed JSON-RPC over Unix sockets.
pub struct ControlClient {
    stream: UnixStream,
    token: Option<String>,
    next_id: u64,
    pending_events: Vec<EventFrame>,
}

impl ControlClient {
    /// Connects to `path` (`owner.sock` when `token` is `None`, `aimd.sock` when `Some`).
    pub fn connect(path: &Path, token: Option<String>) -> Result<Self, ClientError> {
        let stream = connect_unix(path)?;
        Ok(Self {
            stream,
            token,
            next_id: 1,
            pending_events: Vec::new(),
        })
    }

    /// Sets an optional read timeout on the underlying socket.
    pub fn set_read_timeout(&self, timeout: Option<Duration>) -> io::Result<()> {
        self.stream.set_read_timeout(timeout)
    }

    /// Sets an optional write timeout on the underlying socket.
    pub fn set_write_timeout(&self, timeout: Option<Duration>) -> io::Result<()> {
        self.stream.set_write_timeout(timeout)
    }

    /// Sends a raw JSON-RPC request and waits for its matching response.
    pub fn call_raw(&mut self, method: &str, params: Value) -> Result<Value, ClientError> {
        let id = self.next_id;
        self.next_id += 1;

        let req = Request {
            id,
            method: method.to_owned(),
            params,
            token: self.token.clone(),
        };
        write_control_frame(&mut self.stream, &req).map_err(ClientError::Io)?;

        loop {
            let msg: ServerMessage =
                read_control_frame(&mut self.stream).map_err(ClientError::Io)?;
            match msg {
                ServerMessage::Event(ev) => self.pending_events.push(ev),
                ServerMessage::Response(resp) if resp.id == id => {
                    if let Some(err) = resp.error {
                        return if err.code == ErrorCode::PermissionDenied {
                            Err(ClientError::PermissionDenied(err.message))
                        } else {
                            Err(ClientError::Rpc(err))
                        };
                    }
                    return Ok(resp.result.unwrap_or(Value::Null));
                }
                ServerMessage::Response(resp) => {
                    return Err(ClientError::Io(io::Error::new(
                        io::ErrorKind::InvalidData,
                        format!("unexpected response id {} (expected {id})", resp.id),
                    )));
                }
            }
        }
    }

    /// Sends a typed RPC request and deserializes the typed response.
    pub fn call<P: Serialize, R: DeserializeOwned>(
        &mut self,
        method: &str,
        params: &P,
    ) -> Result<R, ClientError> {
        let params_val =
            serde_json::to_value(params).map_err(|e| ClientError::Io(io::Error::other(e)))?;
        let res = self.call_raw(method, params_val)?;
        serde_json::from_value(res)
            .map_err(|e| ClientError::Io(io::Error::new(io::ErrorKind::InvalidData, e)))
    }

    /// Reads the next event frame after calling `session.attach`.
    pub fn read_event(&mut self) -> Result<EventFrame, ClientError> {
        if !self.pending_events.is_empty() {
            return Ok(self.pending_events.remove(0));
        }
        loop {
            let msg: ServerMessage =
                read_control_frame(&mut self.stream).map_err(ClientError::Io)?;
            match msg {
                ServerMessage::Event(ev) => return Ok(ev),
                ServerMessage::Response(Response {
                    error: Some(err), ..
                }) => return Err(ClientError::Rpc(err)),
                ServerMessage::Response(_) => continue,
            }
        }
    }
}

/// Blocking binary data-plane client attached to a single block.
pub struct DataClient {
    stream: UnixStream,
}

impl DataClient {
    /// Connects to `path`, performs the `data.attach` JSON handshake, and reads
    /// the initial `0x04` VT replay snapshot.
    pub fn attach(
        path: &Path,
        block: BlockId,
        token: Option<String>,
    ) -> Result<(Self, Vec<u8>), ClientError> {
        let mut stream = connect_unix(path)?;
        let req = Request {
            id: 1,
            method: "data.attach".to_owned(),
            params: serde_json::to_value(DataAttachParams { block })
                .map_err(|e| ClientError::Io(io::Error::other(e)))?,
            token,
        };
        write_control_frame(&mut stream, &req).map_err(ClientError::Io)?;
        let resp: Response = read_control_frame(&mut stream).map_err(ClientError::Io)?;
        if let Some(err) = resp.error {
            return if err.code == ErrorCode::PermissionDenied {
                Err(ClientError::PermissionDenied(err.message))
            } else {
                Err(ClientError::Rpc(err))
            };
        }

        let mut snapshot = Vec::new();
        let frame_type = read_data_frame(&mut stream, &mut snapshot).map_err(ClientError::Io)?;
        if frame_type != FRAME_VT_SNAPSHOT {
            return Err(ClientError::Io(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("expected initial 0x04 VT snapshot frame, got 0x{frame_type:02x}"),
            )));
        }
        Ok((Self { stream }, snapshot))
    }

    /// Sets an optional read timeout on the data stream.
    pub fn set_read_timeout(&self, timeout: Option<Duration>) -> io::Result<()> {
        self.stream.set_read_timeout(timeout)
    }

    /// Reads the next binary data frame into `buf`, returning its type byte.
    pub fn read_frame(&mut self, buf: &mut Vec<u8>) -> io::Result<u8> {
        read_data_frame(&mut self.stream, buf)
    }

    /// Sends raw terminal input bytes (`0x02`) to the block's PTY.
    pub fn send_input(&mut self, bytes: &[u8]) -> io::Result<()> {
        write_data_frame(&mut self.stream, FRAME_INPUT, bytes)
    }

    /// Sends a terminal resize (`0x03`) to the block's PTY.
    pub fn send_resize(&mut self, resize: ResizePayload) -> io::Result<()> {
        let payload = resize.encode();
        write_data_frame(&mut self.stream, FRAME_RESIZE, &payload)
    }
}
