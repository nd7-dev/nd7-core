//! Binary data-plane framing (`0x01`..`0x0B`), designed for batching,
//! negotiated zstd compression, viewport flood resync, streaming file uploads,
//! and minimal copies.

use std::io::{self, Read, Write};

use serde::{Deserialize, Serialize};

use crate::control::write_all_vectored;

/// Maximum allowed binary data-plane payload size (32 MiB, e.g. large VT replay snapshot).
pub const MAX_DATA_FRAME_BYTES: usize = 32 * 1024 * 1024;

/// Minimum raw PTY batch size before zstd compression is attempted for `0x06`.
pub const ZSTD_OUTPUT_THRESHOLD_BYTES: usize = 1024;

/// Server → client: raw PTY output bytes.
pub const FRAME_PTY_OUTPUT: u8 = 0x01;
/// Client → server: raw terminal input bytes.
pub const FRAME_INPUT: u8 = 0x02;
/// Client → server: terminal grid resize (`cols`, `rows`, optional pixel cell dimensions).
pub const FRAME_RESIZE: u8 = 0x03;
/// Server → client: initial/resync VT replay snapshot sent immediately after `data.attach`.
pub const FRAME_VT_SNAPSHOT: u8 = 0x04;
/// Server → client: zstd-compressed full VT replay snapshot (negotiated via `accept_zstd`).
pub const FRAME_VT_SNAPSHOT_ZSTD: u8 = 0x05;
/// Server → client: zstd-compressed PTY output batch (negotiated via `accept_zstd`).
pub const FRAME_PTY_OUTPUT_ZSTD: u8 = 0x06;
/// Server → client: zstd-compressed visible-viewport-only VT resync sent during WAN congestion.
pub const FRAME_VT_VIEWPORT_ZSTD: u8 = 0x07;
/// Local hub → client: JSON-encoded link status update during transparent stream splicing.
pub const FRAME_LINK_STATUS: u8 = 0x08;
/// Client → server: raw file upload chunk (max [`MAX_FILE_CHUNK_BYTES`]).
pub const FRAME_FILE_CHUNK: u8 = 0x09;
/// Client → server: zstd-compressed file upload chunk (uncompressed max [`MAX_FILE_CHUNK_BYTES`]).
pub const FRAME_FILE_CHUNK_ZSTD: u8 = 0x0A;
/// Client → server: zero-length end-of-file marker committing a `file.upload` stream.
pub const FRAME_FILE_END: u8 = 0x0B;

/// Maximum uncompressed chunk size for `file.upload` binary frames (256 KiB).
pub const MAX_FILE_CHUNK_BYTES: usize = 256 * 1024;
/// Default maximum single-file upload size enforced by `file.upload` (100 MiB).
pub const DEFAULT_MAX_UPLOAD_BYTES: u64 = 100 * 1024 * 1024;

/// Returns `true` when `filename` is likely compressible (skipping zstd for
/// already-compressed media, image, PDF, and archive formats).
pub fn should_compress_upload_filename(filename: &str) -> bool {
    let Some((_, ext)) = filename.rsplit_once('.') else {
        return true;
    };
    !matches!(
        ext.to_ascii_lowercase().as_str(),
        "png"
            | "jpg"
            | "jpeg"
            | "webp"
            | "heic"
            | "heif"
            | "gif"
            | "avif"
            | "mp4"
            | "mov"
            | "m4v"
            | "mkv"
            | "webm"
            | "pdf"
            | "zip"
            | "gz"
            | "tgz"
            | "bz2"
            | "xz"
            | "zst"
            | "7z"
            | "rar"
            | "dmg"
            | "mp3"
            | "aac"
            | "m4a"
            | "ogg"
            | "opus"
            | "flac"
            | "woff"
            | "woff2"
    )
}

/// Payload for a [`FRAME_LINK_STATUS`] (`0x08`) frame emitted by local `aimd`'s stream splicer.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LinkStatusPayload {
    /// `"connected"`, `"reconnecting"`, or `"disconnected"`.
    pub state: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub host: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub transport: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rtt_ms: Option<u32>,
    #[serde(default)]
    pub attempt: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
}

/// Compresses a data-plane payload with zstd (fast level 1 for interactive latency).
pub fn compress_frame_payload(raw: &[u8]) -> io::Result<Vec<u8>> {
    zstd::bulk::compress(raw, 1)
}

/// Decompresses a zstd data-plane payload with a strict upper bound (`max_bytes`)
/// to guard against zip-bomb OOM attacks.
pub fn decompress_frame_payload(compressed: &[u8], max_bytes: usize) -> io::Result<Vec<u8>> {
    let limit = max_bytes.min(MAX_DATA_FRAME_BYTES);
    let mut decoder = zstd::stream::read::Decoder::new(compressed)?;
    // Cap zstd's internal window allocation so a tiny crafted frame with a huge
    // windowLog cannot allocate 128 MiB+ before emitting output, while keeping
    // the RFC 8878 §3.1.1.1.2 minimum of 8 MiB (windowLog 23) so standard
    // streaming encoders (e.g. `zstd::stream::encode_all`, `ZSTD_compressStream`)
    // interoperate cleanly on 256 KiB `file.upload` chunks.
    let window_log = limit
        .max(1024)
        .next_power_of_two()
        .trailing_zeros()
        .clamp(23, 25);
    decoder.window_log_max(window_log)?;
    let mut out = Vec::new();
    let mut buf = [0u8; 8192];
    loop {
        let n = match decoder.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => n,
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(io::Error::new(io::ErrorKind::InvalidData, e)),
        };
        if out.len().saturating_add(n) > limit {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("decompressed data frame exceeds max limit of {limit} bytes"),
            ));
        }
        out.extend_from_slice(&buf[..n]);
    }
    Ok(out)
}

/// Payload for a [`FRAME_RESIZE`] (`0x03`) frame.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ResizePayload {
    pub cols: u16,
    pub rows: u16,
    pub cell_width_px: Option<u16>,
    pub cell_height_px: Option<u16>,
}

impl ResizePayload {
    /// Encodes the resize payload as 4 bytes (cols, rows) or 8 bytes (+ cell pixels), big-endian.
    pub fn encode(&self) -> Vec<u8> {
        match (self.cell_width_px, self.cell_height_px) {
            (Some(cw), Some(ch)) => {
                let mut out = Vec::with_capacity(8);
                out.extend_from_slice(&self.cols.to_be_bytes());
                out.extend_from_slice(&self.rows.to_be_bytes());
                out.extend_from_slice(&cw.to_be_bytes());
                out.extend_from_slice(&ch.to_be_bytes());
                out
            }
            _ => {
                let mut out = Vec::with_capacity(4);
                out.extend_from_slice(&self.cols.to_be_bytes());
                out.extend_from_slice(&self.rows.to_be_bytes());
                out
            }
        }
    }

    /// Decodes a 4-byte or 8-byte big-endian resize payload.
    pub fn decode(bytes: &[u8]) -> io::Result<Self> {
        match bytes.len() {
            4 => Ok(Self {
                cols: u16::from_be_bytes([bytes[0], bytes[1]]),
                rows: u16::from_be_bytes([bytes[2], bytes[3]]),
                cell_width_px: None,
                cell_height_px: None,
            }),
            8 => Ok(Self {
                cols: u16::from_be_bytes([bytes[0], bytes[1]]),
                rows: u16::from_be_bytes([bytes[2], bytes[3]]),
                cell_width_px: Some(u16::from_be_bytes([bytes[4], bytes[5]])),
                cell_height_px: Some(u16::from_be_bytes([bytes[6], bytes[7]])),
            }),
            n => Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("invalid resize payload length {n} (expected 4 or 8)"),
            )),
        }
    }
}

/// Builds the 5-byte binary data-plane header (`u32` big-endian length = `1 + payload_len`,
/// followed by the 1-byte frame type).
pub fn encode_data_header(frame_type: u8, payload_len: usize) -> io::Result<[u8; 5]> {
    if payload_len > MAX_DATA_FRAME_BYTES {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!("data frame size {payload_len} exceeds max {MAX_DATA_FRAME_BYTES}"),
        ));
    }
    let total = (payload_len + 1) as u32;
    let [b0, b1, b2, b3] = total.to_be_bytes();
    Ok([b0, b1, b2, b3, frame_type])
}

/// Writes one binary data-plane frame using vectored I/O (zero payload copy).
pub fn write_data_frame<W: Write>(w: &mut W, frame_type: u8, payload: &[u8]) -> io::Result<()> {
    let header = encode_data_header(frame_type, payload.len())?;
    write_all_vectored(w, &header, payload)
}

/// Reads one binary data-plane frame into `buf` (reusing its allocation) and returns
/// the frame type byte (`0x01`..`0x04`).
pub fn read_data_frame<R: Read>(r: &mut R, buf: &mut Vec<u8>) -> io::Result<u8> {
    let mut header = [0u8; 5];
    r.read_exact(&mut header[..4])?;
    let total_len = u32::from_be_bytes([header[0], header[1], header[2], header[3]]) as usize;
    if total_len == 0 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "data frame length must be at least 1 byte for frame type",
        ));
    }
    let payload_len = total_len - 1;
    if payload_len > MAX_DATA_FRAME_BYTES {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("data frame size {payload_len} exceeds max {MAX_DATA_FRAME_BYTES}"),
        ));
    }
    r.read_exact(&mut header[4..5])?;
    buf.clear();
    buf.reserve(payload_len.min(64 * 1024));
    if payload_len > 0 {
        r.by_ref().take(payload_len as u64).read_to_end(buf)?;
        if buf.len() < payload_len {
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                format!(
                    "truncated data frame: expected {payload_len} bytes, got {}",
                    buf.len()
                ),
            ));
        }
    }
    Ok(header[4])
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn data_frame_round_trips_with_reused_buffer() {
        let mut wire = Vec::new();
        write_data_frame(&mut wire, FRAME_VT_SNAPSHOT, b"\x1b[2Jhello").unwrap();
        write_data_frame(&mut wire, FRAME_PTY_OUTPUT, b"world").unwrap();
        write_data_frame(&mut wire, FRAME_PTY_OUTPUT, b"").unwrap();

        let mut cursor = &wire[..];
        let mut buf = Vec::new();

        assert_eq!(
            read_data_frame(&mut cursor, &mut buf).unwrap(),
            FRAME_VT_SNAPSHOT
        );
        assert_eq!(buf, b"\x1b[2Jhello");

        assert_eq!(
            read_data_frame(&mut cursor, &mut buf).unwrap(),
            FRAME_PTY_OUTPUT
        );
        assert_eq!(buf, b"world");

        assert_eq!(
            read_data_frame(&mut cursor, &mut buf).unwrap(),
            FRAME_PTY_OUTPUT
        );
        assert!(buf.is_empty());
    }

    #[test]
    fn resize_payload_round_trips_with_and_without_pixels() {
        let basic = ResizePayload {
            cols: 120,
            rows: 40,
            cell_width_px: None,
            cell_height_px: None,
        };
        assert_eq!(ResizePayload::decode(&basic.encode()).unwrap(), basic);

        let with_px = ResizePayload {
            cols: 80,
            rows: 24,
            cell_width_px: Some(16),
            cell_height_px: Some(32),
        };
        assert_eq!(ResizePayload::decode(&with_px.encode()).unwrap(), with_px);
        assert!(ResizePayload::decode(&[0, 1, 2]).is_err());
    }

    #[test]
    fn zstd_payload_round_trips_and_enforces_limit() {
        let raw = "hello aim roam terminal output line\r\n".repeat(400);
        let compressed = compress_frame_payload(raw.as_bytes()).unwrap();
        assert!(
            compressed.len() < raw.len() / 5,
            "expected strong compression on repetitive VT text: {} -> {}",
            raw.len(),
            compressed.len()
        );
        let restored = decompress_frame_payload(&compressed, MAX_DATA_FRAME_BYTES).unwrap();
        assert_eq!(restored, raw.as_bytes());

        // Decompression cap must reject payloads larger than limit (zip-bomb guard).
        let err = decompress_frame_payload(&compressed, 512).unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::InvalidData);
    }

    #[test]
    fn link_status_frame_round_trips() {
        let status = LinkStatusPayload {
            state: "reconnecting".to_owned(),
            host: Some("gpu1".to_owned()),
            transport: Some("quic".to_owned()),
            rtt_ms: Some(18),
            attempt: 2,
            message: Some("migrating socket".to_owned()),
        };
        let encoded = serde_json::to_vec(&status).unwrap();
        let mut wire = Vec::new();
        write_data_frame(&mut wire, FRAME_LINK_STATUS, &encoded).unwrap();
        let mut buf = Vec::new();
        assert_eq!(
            read_data_frame(&mut &wire[..], &mut buf).unwrap(),
            FRAME_LINK_STATUS
        );
        let decoded: LinkStatusPayload = serde_json::from_slice(&buf).unwrap();
        assert_eq!(decoded, status);
    }
}
