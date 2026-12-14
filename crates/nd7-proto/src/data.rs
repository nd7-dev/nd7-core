//! Binary data-plane framing (`0x01`..`0x04`), designed for batching and minimal copies.

use std::io::{self, Read, Write};

use crate::control::write_all_vectored;

/// Maximum allowed binary data-plane payload size (32 MiB, e.g. large VT replay snapshot).
pub const MAX_DATA_FRAME_BYTES: usize = 32 * 1024 * 1024;

/// Server → client: raw PTY output bytes.
pub const FRAME_PTY_OUTPUT: u8 = 0x01;
/// Client → server: raw terminal input bytes.
pub const FRAME_INPUT: u8 = 0x02;
/// Client → server: terminal grid resize (`cols`, `rows`, optional pixel cell dimensions).
pub const FRAME_RESIZE: u8 = 0x03;
/// Server → client: initial VT replay snapshot sent immediately after `data.attach`.
pub const FRAME_VT_SNAPSHOT: u8 = 0x04;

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
    buf.resize(payload_len, 0);
    if payload_len > 0 {
        r.read_exact(buf)?;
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
}
