//! Synchronous blocking Unix-socket client for `aimd` control and data planes.

use std::{
    collections::VecDeque,
    fmt, fs,
    io::{self, Read, Seek, SeekFrom},
    os::unix::{io::AsRawFd, net::UnixStream},
    path::Path,
    time::Duration,
};

use serde::{Serialize, de::DeserializeOwned};
use serde_json::Value;
use sha2::{Digest, Sha256};

use crate::{
    control::{
        ErrorCode, EventFrame, Request, Response, RpcError, ServerMessage, read_control_frame,
        write_control_frame,
    },
    data::{
        DEFAULT_MAX_UPLOAD_BYTES, FRAME_FILE_CHUNK, FRAME_FILE_CHUNK_ZSTD, FRAME_FILE_END,
        FRAME_INPUT, FRAME_PTY_OUTPUT, FRAME_PTY_OUTPUT_ZSTD, FRAME_RESIZE, FRAME_VT_SNAPSHOT,
        FRAME_VT_SNAPSHOT_ZSTD, FRAME_VT_VIEWPORT_ZSTD, MAX_DATA_FRAME_BYTES, MAX_FILE_CHUNK_BYTES,
        ResizePayload, compress_frame_payload, decompress_frame_payload, read_data_frame,
        should_compress_upload_filename, write_data_frame,
    },
    id::BlockId,
    methods::{
        DataAttachParams, DataAttachResult, FileUploadCompleteResult, FileUploadParams,
        FileUploadReadyResult,
    },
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

/// Maximum number of server-pushed events buffered on a [`ControlClient`]
/// while awaiting an RPC response before failing closed.
pub const MAX_PENDING_CONTROL_EVENTS: usize = 4096;

/// Blocking control-plane client speaking length-prefixed JSON-RPC over Unix sockets.
pub struct ControlClient {
    stream: UnixStream,
    token: Option<String>,
    host: Option<String>,
    next_id: u64,
    pending_events: VecDeque<EventFrame>,
}

impl ControlClient {
    /// Connects to `path` (`owner.sock` when `token` is `None`, `aimd.sock` when `Some`).
    pub fn connect(path: &Path, token: Option<String>) -> Result<Self, ClientError> {
        let stream = connect_unix(path)?;
        Ok(Self {
            stream,
            token,
            host: None,
            next_id: 1,
            pending_events: VecDeque::new(),
        })
    }

    /// Sets an optional remote host target routed by local `aimd` (`owner.sock` only).
    pub fn with_host(mut self, host: Option<String>) -> Self {
        self.host = host;
        self
    }

    /// Updates the remote host target on an existing control client.
    pub fn set_host(&mut self, host: Option<String>) {
        self.host = host;
    }

    /// Returns the currently targeted remote host, if any.
    pub fn host(&self) -> Option<&str> {
        self.host.as_deref()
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
            host: self.host.clone(),
        };
        write_control_frame(&mut self.stream, &req).map_err(ClientError::Io)?;

        loop {
            let msg: ServerMessage =
                read_control_frame(&mut self.stream).map_err(ClientError::Io)?;
            match msg {
                ServerMessage::Event(ev) => {
                    if self.pending_events.len() >= MAX_PENDING_CONTROL_EVENTS {
                        return Err(ClientError::Io(io::Error::other(format!(
                            "pending control event queue exceeded max of {MAX_PENDING_CONTROL_EVENTS} events"
                        ))));
                    }
                    self.pending_events.push_back(ev);
                }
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
        if let Some(ev) = self.pending_events.pop_front() {
            return Ok(ev);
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

/// Options for [`DataClient::attach_with_options`].
#[derive(Debug, Clone, Default)]
pub struct DataAttachOptions {
    pub token: Option<String>,
    pub host: Option<String>,
    pub last_seq: Option<u64>,
    pub accept_zstd: bool,
    pub remote_pacing: bool,
    pub accept_link_status: bool,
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
        let (client, snapshot, _ack) = Self::attach_with_options(
            path,
            block,
            DataAttachOptions {
                token,
                ..Default::default()
            },
        )?;
        Ok((client, snapshot))
    }

    /// Connects to `path`, performs `data.attach` with full Aim Roam options
    /// (remote `host`, `last_seq` delta resume, zstd compression, remote pacing,
    /// and `0x08` link-status frames), returning `(client, initial_vt_bytes, ack)`.
    pub fn attach_with_options(
        path: &Path,
        block: BlockId,
        opts: DataAttachOptions,
    ) -> Result<(Self, Vec<u8>, DataAttachResult), ClientError> {
        let mut stream = connect_unix(path)?;
        let req = Request {
            id: 1,
            method: "data.attach".to_owned(),
            params: serde_json::to_value(DataAttachParams {
                block,
                last_seq: opts.last_seq,
                accept_zstd: opts.accept_zstd,
                remote_pacing: opts.remote_pacing,
                accept_link_status: opts.accept_link_status,
            })
            .map_err(|e| ClientError::Io(io::Error::other(e)))?,
            token: opts.token,
            host: opts.host,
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
        let ack: DataAttachResult = serde_json::from_value(resp.result.unwrap_or(Value::Null))
            .map_err(|e| ClientError::Io(io::Error::new(io::ErrorKind::InvalidData, e)))?;

        let mut initial = Vec::new();
        let frame_type = read_data_frame(&mut stream, &mut initial).map_err(ClientError::Io)?;
        let decoded = match frame_type {
            FRAME_VT_SNAPSHOT | FRAME_PTY_OUTPUT => initial,
            FRAME_VT_SNAPSHOT_ZSTD | FRAME_PTY_OUTPUT_ZSTD | FRAME_VT_VIEWPORT_ZSTD => {
                decompress_frame_payload(&initial, MAX_DATA_FRAME_BYTES).map_err(ClientError::Io)?
            }
            other => {
                return Err(ClientError::Io(io::Error::new(
                    io::ErrorKind::InvalidData,
                    format!(
                        "expected initial VT snapshot/delta frame (0x01/0x04/0x05/0x06/0x07), got 0x{other:02x}"
                    ),
                )));
            }
        };
        Ok((Self { stream }, decoded, ack))
    }

    /// Clones the underlying Unix socket so one thread can read while another writes.
    pub fn try_clone(&self) -> io::Result<Self> {
        Ok(Self {
            stream: self.stream.try_clone()?,
        })
    }

    /// Returns the raw file descriptor of the underlying Unix socket.
    pub fn as_raw_fd(&self) -> std::os::unix::io::RawFd {
        self.stream.as_raw_fd()
    }

    /// Sets an optional read timeout on the data stream.
    pub fn set_read_timeout(&self, timeout: Option<Duration>) -> io::Result<()> {
        self.stream.set_read_timeout(timeout)
    }

    /// Reads the next binary data frame into `buf`, returning its type byte.
    pub fn read_frame(&mut self, buf: &mut Vec<u8>) -> io::Result<u8> {
        read_data_frame(&mut self.stream, buf)
    }

    /// Reads the next binary data frame, transparently decompressing `0x05`/`0x06`/`0x07`
    /// zstd payloads into `buf` and returning the original frame type byte.
    pub fn read_frame_decoded(&mut self, buf: &mut Vec<u8>) -> io::Result<u8> {
        let frame_type = read_data_frame(&mut self.stream, buf)?;
        match frame_type {
            FRAME_VT_SNAPSHOT_ZSTD | FRAME_PTY_OUTPUT_ZSTD | FRAME_VT_VIEWPORT_ZSTD => {
                let raw = decompress_frame_payload(buf, MAX_DATA_FRAME_BYTES)?;
                *buf = raw;
            }
            _ => {}
        }
        Ok(frame_type)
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

/// Streams a local file to `aimd` (or a remote Aim Roam host when `host` is
/// `Some`) over `file.upload` binary chunk frames (`0x09`/`0x0A`/`0x0B`),
/// verifying exact byte count and SHA-256 end-to-end.
pub fn upload_file(
    socket_path: &Path,
    token: Option<String>,
    host: Option<String>,
    file_path: &Path,
    block: Option<BlockId>,
) -> Result<FileUploadCompleteResult, ClientError> {
    let resolved = fs::canonicalize(file_path).map_err(ClientError::Io)?;
    let mut f = fs::File::open(&resolved).map_err(ClientError::Io)?;
    let meta = f.metadata().map_err(ClientError::Io)?;
    if !meta.is_file() {
        return Err(ClientError::Rpc(RpcError::new(
            ErrorCode::InvalidParams,
            format!("{} is not a regular file", file_path.display()),
        )));
    }
    let size = meta.len();
    if size > DEFAULT_MAX_UPLOAD_BYTES {
        return Err(ClientError::Rpc(RpcError::new(
            ErrorCode::LimitExceeded,
            format!(
                "file size {size} bytes exceeds maximum allowed upload size ({DEFAULT_MAX_UPLOAD_BYTES} bytes)"
            ),
        )));
    }
    let filename = file_path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("upload.bin")
        .to_owned();

    // Pass 1: streaming SHA-256 digest in O(1) memory on the pinned open FD.
    let mut hasher = Sha256::new();
    {
        let mut limited = (&mut f).take(size);
        let mut buf = vec![0u8; 64 * 1024];
        let mut hashed = 0u64;
        loop {
            let n = limited.read(&mut buf).map_err(ClientError::Io)?;
            if n == 0 {
                break;
            }
            hasher.update(&buf[..n]);
            hashed += n as u64;
        }
        if hashed != size {
            return Err(ClientError::Io(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                format!("file shrank while hashing: expected {size} bytes, read {hashed}"),
            )));
        }
    }
    let digest = hasher.finalize();
    let mut sha256 = String::with_capacity(64);
    for b in digest {
        use std::fmt::Write as _;
        let _ = write!(&mut sha256, "{b:02x}");
    }

    // Pass 2: stream over dedicated Unix socket upgraded via `file.upload`.
    let mut stream = connect_unix(socket_path)?;
    let req = Request {
        id: 1,
        method: "file.upload".to_owned(),
        params: serde_json::to_value(FileUploadParams {
            filename: filename.clone(),
            size,
            sha256: sha256.clone(),
            block,
        })
        .map_err(|e| ClientError::Io(io::Error::other(e)))?,
        token,
        host,
    };
    write_control_frame(&mut stream, &req).map_err(ClientError::Io)?;

    let ready_resp: Response = read_control_frame(&mut stream).map_err(ClientError::Io)?;
    if let Some(err) = ready_resp.error {
        return if err.code == ErrorCode::PermissionDenied {
            Err(ClientError::PermissionDenied(err.message))
        } else {
            Err(ClientError::Rpc(err))
        };
    }
    let ready: FileUploadReadyResult =
        serde_json::from_value(ready_resp.result.unwrap_or(Value::Null))
            .map_err(|e| ClientError::Io(io::Error::new(io::ErrorKind::InvalidData, e)))?;

    let chunk_size = ready.max_chunk_bytes.clamp(4096, MAX_FILE_CHUNK_BYTES);
    let try_zstd = ready.accepts_zstd && should_compress_upload_filename(&filename);

    f.seek(SeekFrom::Start(0)).map_err(ClientError::Io)?;
    let mut limited = (&mut f).take(size);
    let mut buf = vec![0u8; chunk_size];
    loop {
        let n = limited.read(&mut buf).map_err(ClientError::Io)?;
        if n == 0 {
            break;
        }
        let slice = &buf[..n];
        if try_zstd
            && slice.len() >= 1024
            && let Ok(compressed) = compress_frame_payload(slice)
            && compressed.len() < slice.len()
        {
            write_data_frame(&mut stream, FRAME_FILE_CHUNK_ZSTD, &compressed)
                .map_err(ClientError::Io)?;
        } else {
            write_data_frame(&mut stream, FRAME_FILE_CHUNK, slice).map_err(ClientError::Io)?;
        }
    }
    write_data_frame(&mut stream, FRAME_FILE_END, &[]).map_err(ClientError::Io)?;

    let final_resp: Response = read_control_frame(&mut stream).map_err(ClientError::Io)?;
    if let Some(err) = final_resp.error {
        return if err.code == ErrorCode::PermissionDenied {
            Err(ClientError::PermissionDenied(err.message))
        } else {
            Err(ClientError::Rpc(err))
        };
    }
    serde_json::from_value(final_resp.result.unwrap_or(Value::Null))
        .map_err(|e| ClientError::Io(io::Error::new(io::ErrorKind::InvalidData, e)))
}
