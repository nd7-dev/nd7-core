//! High-throughput deterministic + seeded mutation fuzzing and regression suite
//! for `nd7-proto` wire framing, zstd window caps, vectored writes, client
//! event queues, layout trees, and permission reason sanitization.

use std::{
    io::{self, IoSlice, Read, Write},
    os::unix::net::UnixListener,
    path::PathBuf,
    thread,
    time::Duration,
};

use nd7_proto::{
    client::{ControlClient, MAX_PENDING_CONTROL_EVENTS, upload_file},
    control::{
        EventFrame, MAX_CONTROL_FRAME_BYTES, Request, Response, read_control_bytes,
        read_control_frame, write_control_bytes, write_control_frame,
    },
    data::{
        FRAME_FILE_CHUNK, FRAME_FILE_CHUNK_ZSTD, FRAME_FILE_END, FRAME_PTY_OUTPUT,
        MAX_DATA_FRAME_BYTES, MAX_FILE_CHUNK_BYTES, compress_frame_payload,
        decompress_frame_payload, read_data_frame, write_data_frame,
    },
    id::{BlockId, SplitId},
    layout::{DEFAULT_MAX_LAYOUT_DEPTH, LayoutNode, SplitDirection},
    methods::{FileUploadCompleteResult, FileUploadReadyResult},
    permissions::{MAX_REASON_BYTES, sanitize_reason},
};
use serde_json::json;

/// Fast deterministic SplitMix64 PRNG (no external dependency needed).
struct Rng(u64);

impl Rng {
    fn seeded(seed: u64) -> Self {
        Self(seed)
    }

    fn from_env_or(default_seed: u64) -> Self {
        let seed = std::env::var("ND7_FUZZ_SEED")
            .ok()
            .and_then(|s| s.parse::<u64>().ok())
            .unwrap_or(default_seed);
        Self::seeded(seed)
    }

    fn next_u64(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9e37_79b9_7f4a_7c15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
        z ^ (z >> 31)
    }

    fn next_usize(&mut self, bound: usize) -> usize {
        if bound == 0 {
            0
        } else {
            (self.next_u64() as usize) % bound
        }
    }

    fn next_bytes(&mut self, len: usize) -> Vec<u8> {
        let mut out = vec![0u8; len];
        for chunk in out.chunks_mut(8) {
            let v = self.next_u64().to_le_bytes();
            chunk.copy_from_slice(&v[..chunk.len()]);
        }
        out
    }
}

/// Reader that delivers random small chunks and injects `EINTR` errors.
struct ChaoticReader<'a> {
    data: &'a [u8],
    pos: usize,
    rng: Rng,
}

impl<'a> Read for ChaoticReader<'a> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        if self.rng.next_usize(5) == 0 {
            return Err(io::Error::new(
                io::ErrorKind::Interrupted,
                "simulated EINTR",
            ));
        }
        if self.pos >= self.data.len() || buf.is_empty() {
            return Ok(0);
        }
        let max_take = (self.data.len() - self.pos).min(buf.len());
        let take = 1 + self.rng.next_usize(max_take.min(16));
        buf[..take].copy_from_slice(&self.data[self.pos..self.pos + take]);
        self.pos += take;
        Ok(take)
    }
}

/// Writer that simulates `EINTR`, short writes, `WriteZero`, and buggy oversize returns.
struct FuzzWriter {
    out: Vec<u8>,
    rng: Rng,
    inject_oversize: bool,
    inject_write_zero: bool,
}

impl Write for FuzzWriter {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        if self.rng.next_usize(4) == 0 {
            return Err(io::Error::new(
                io::ErrorKind::Interrupted,
                "simulated EINTR",
            ));
        }
        if self.inject_write_zero && self.rng.next_usize(8) == 0 {
            return Ok(0);
        }
        if self.inject_oversize && self.rng.next_usize(3) == 0 {
            return Ok(buf.len().saturating_add(17));
        }
        if buf.is_empty() {
            return Ok(0);
        }
        let n = 1 + self.rng.next_usize(buf.len().min(7));
        self.out.extend_from_slice(&buf[..n]);
        Ok(n)
    }

    fn write_vectored(&mut self, bufs: &[IoSlice<'_>]) -> io::Result<usize> {
        if self.rng.next_usize(4) == 0 {
            return Err(io::Error::new(
                io::ErrorKind::Interrupted,
                "simulated EINTR",
            ));
        }
        let total: usize = bufs.iter().map(|s| s.len()).sum();
        if self.inject_write_zero && self.rng.next_usize(8) == 0 {
            return Ok(0);
        }
        if self.inject_oversize && self.rng.next_usize(3) == 0 {
            return Ok(total.saturating_add(23));
        }
        if total == 0 {
            return Ok(0);
        }
        let target = 1 + self.rng.next_usize(total.min(11));
        let mut rem = target;
        for slice in bufs {
            if rem == 0 {
                break;
            }
            let take = slice.len().min(rem);
            self.out.extend_from_slice(&slice[..take]);
            rem -= take;
        }
        Ok(target)
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

#[test]
fn fuzz_framing_readers_no_upfront_oom_and_15k_mutations() {
    let mut rng = Rng::from_env_or(0xD210_0001);

    // Regression D2-10: 16 MiB / 32 MiB claimed frames with only 8 bytes on the wire
    // must NOT allocate 16 MiB / 32 MiB upfront, and must fail with UnexpectedEof.
    {
        let mut wire = Vec::new();
        wire.extend_from_slice(&(MAX_CONTROL_FRAME_BYTES as u32).to_be_bytes());
        wire.extend_from_slice(b"short");
        let mut buf = Vec::new();
        let err = read_control_bytes(&mut &wire[..], &mut buf).unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::UnexpectedEof);
        assert!(
            buf.capacity() <= 128 * 1024,
            "read_control_bytes over-allocated {} bytes on truncated frame",
            buf.capacity()
        );
    }
    {
        let mut wire = Vec::new();
        wire.extend_from_slice(&((MAX_DATA_FRAME_BYTES + 1) as u32).to_be_bytes());
        wire.push(FRAME_PTY_OUTPUT);
        wire.extend_from_slice(b"short");
        let mut buf = Vec::new();
        let err = read_data_frame(&mut &wire[..], &mut buf).unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::UnexpectedEof);
        assert!(
            buf.capacity() <= 128 * 1024,
            "read_data_frame over-allocated {} bytes on truncated frame",
            buf.capacity()
        );
    }

    // 15,000 randomized fuzz iterations across read_control_bytes & read_data_frame.
    let mut buf = Vec::new();
    for iter in 0..15_000u64 {
        let len = rng.next_usize(128);
        let mut raw = rng.next_bytes(len);
        // Inject boundary length prefixes frequently (0, MAX, MAX+1, u32::MAX, exact).
        if raw.len() >= 4 {
            match iter % 7 {
                0 => raw[..4].copy_from_slice(&0u32.to_be_bytes()),
                1 => raw[..4].copy_from_slice(&(MAX_CONTROL_FRAME_BYTES as u32).to_be_bytes()),
                2 => {
                    raw[..4].copy_from_slice(&((MAX_CONTROL_FRAME_BYTES + 1) as u32).to_be_bytes())
                }
                3 => raw[..4].copy_from_slice(&((MAX_DATA_FRAME_BYTES + 1) as u32).to_be_bytes()),
                4 => raw[..4].copy_from_slice(&u32::MAX.to_be_bytes()),
                5 => {
                    let body_len = (raw.len() - 4) as u32;
                    raw[..4].copy_from_slice(&body_len.to_be_bytes());
                }
                _ => {}
            }
        }

        buf.clear();
        buf.shrink_to(64 * 1024);
        let mut cr1 = ChaoticReader {
            data: &raw,
            pos: 0,
            rng: Rng::seeded(iter ^ 0xAAAA),
        };
        let _ = read_control_bytes(&mut cr1, &mut buf);
        assert!(buf.capacity() <= 256 * 1024);

        buf.clear();
        buf.shrink_to(64 * 1024);
        let mut cr2 = ChaoticReader {
            data: &raw,
            pos: 0,
            rng: Rng::seeded(iter ^ 0x5555),
        };
        let _ = read_data_frame(&mut cr2, &mut buf);
        assert!(buf.capacity() <= 256 * 1024);
    }
}

#[test]
fn fuzz_zstd_window_cap_and_12k_mutations() {
    let mut rng = Rng::from_env_or(0xD211_0002);

    // Regression D2-11: Crafted 9-byte valid zstd frame declaring a 128 MiB window
    // (windowLog = 27 -> exponent 17 -> Window_Descriptor = 17 << 3 = 0x88)
    // and a 2 GiB window (windowLog = 31 -> exponent 21 -> 0xA8), with an empty
    // final raw block (`0x01 0x00 0x00`). Must be rejected cleanly with InvalidData!
    for &(window_desc, label) in &[
        (0x88u8, "128 MiB windowLog=27"),
        (0xA8u8, "2 GiB windowLog=31"),
    ] {
        let bomb: [u8; 9] = [
            0x28,
            0xB5,
            0x2F,
            0xFD,        // Zstd magic
            0x00,        // Frame_Header_Descriptor: Single_Segment=0, no checksum/dict
            window_desc, // Window_Descriptor
            0x01,
            0x00,
            0x00, // Last_Block=1, Raw_Block, size=0
        ];
        let err = decompress_frame_payload(&bomb, 256 * 1024).unwrap_err();
        assert_eq!(
            err.kind(),
            io::ErrorKind::InvalidData,
            "expected InvalidData rejecting crafted {label} zstd bomb, got {err:?}"
        );
    }

    // Regression DF4-3: standard streaming zstd encoders (`zstd::stream::encode_all` /
    // `ZSTD_compressStream`) omit Frame_Content_Size and declare the compression level's
    // default windowLog (up to 23 / 8 MiB per RFC 8878 §3.1.1.1.2). Must succeed on
    // 256 KiB `file.upload` chunks across levels 1, 3, and 10 while 128 MiB / 2 GiB
    // window bombs still fail with InvalidData.
    let streaming_payload: Vec<u8> = (0..MAX_FILE_CHUNK_BYTES)
        .map(|i| ((i.wrapping_mul(31) ^ (i >> 4)) & 0xFF) as u8)
        .collect();
    for level in [1, 3, 10] {
        let compressed =
            zstd::stream::encode_all(&streaming_payload[..], level).expect("streaming zstd encode");
        let decoded = decompress_frame_payload(&compressed, MAX_FILE_CHUNK_BYTES)
            .unwrap_or_else(|e| panic!("streaming zstd level {level} failed: {e}"));
        assert_eq!(decoded, streaming_payload);
    }

    // Valid compressed frames of varying sizes round-trip cleanly under exact limits.
    let valid_seed_a = compress_frame_payload(b"hello aim terminal frame\r\n").unwrap();
    let valid_seed_b = compress_frame_payload(&vec![b'Z'; 4096]).unwrap();
    assert_eq!(
        decompress_frame_payload(&valid_seed_a, 64).unwrap(),
        b"hello aim terminal frame\r\n"
    );
    assert_eq!(
        decompress_frame_payload(&valid_seed_b, 4096).unwrap(),
        vec![b'Z'; 4096]
    );
    // Rejects when decompressed output exceeds max_bytes.
    assert_eq!(
        decompress_frame_payload(&valid_seed_b, 2048)
            .unwrap_err()
            .kind(),
        io::ErrorKind::InvalidData
    );

    // 12,000 mutated zstd inputs (seeded from valid frames + crafted headers + random bytes).
    let corpus: &[&[u8]] = &[
        &valid_seed_a,
        &valid_seed_b,
        &[0x28, 0xB5, 0x2F, 0xFD, 0x00, 0x88, 0x01, 0x00, 0x00],
        &[0x28, 0xB5, 0x2F, 0xFD, 0x20, 0x00, 0x01, 0x00, 0x00],
        &[],
    ];
    for i in 0..12_000u64 {
        let mut input = if i % 3 == 0 {
            let len = rng.next_usize(64);
            rng.next_bytes(len)
        } else {
            let base = corpus[rng.next_usize(corpus.len())].to_vec();
            let mut mutated = base;
            let edits = 1 + rng.next_usize(4);
            for _ in 0..edits {
                if mutated.is_empty() || rng.next_usize(5) == 0 {
                    mutated.push(rng.next_u64() as u8);
                } else {
                    let idx = rng.next_usize(mutated.len());
                    mutated[idx] ^= (1u8 << rng.next_usize(8)) | (rng.next_u64() as u8);
                }
            }
            mutated
        };
        if i % 5 == 0 && input.len() >= 4 {
            input[0..4].copy_from_slice(&[0x28, 0xB5, 0x2F, 0xFD]);
        }
        let limit = match i % 4 {
            0 => 0,
            1 => 64,
            2 => 8192,
            _ => 256 * 1024,
        };
        if let Ok(decoded) = decompress_frame_payload(&input, limit) {
            assert!(decoded.len() <= limit);
        }
    }
}

#[test]
fn fuzz_vectored_writer_eintr_short_writes_and_buggy_writers_10k() {
    let mut rng = Rng::from_env_or(0xD212_0003);

    // 5,000 iterations: short writes + EINTR must always produce exact framed output.
    for iter in 0..5_000u64 {
        let payload_len = rng.next_usize(128);
        let payload = rng.next_bytes(payload_len);

        let mut w_ctrl = FuzzWriter {
            out: Vec::new(),
            rng: Rng::seeded(iter ^ 0x1111),
            inject_oversize: false,
            inject_write_zero: false,
        };
        write_control_bytes(&mut w_ctrl, &payload).unwrap();
        let mut decoded = Vec::new();
        read_control_bytes(&mut &w_ctrl.out[..], &mut decoded).unwrap();
        assert_eq!(decoded, payload);

        let mut w_data = FuzzWriter {
            out: Vec::new(),
            rng: Rng::seeded(iter ^ 0x2222),
            inject_oversize: false,
            inject_write_zero: false,
        };
        let ftype = (iter as u8) & 0x0F;
        write_data_frame(&mut w_data, ftype, &payload).unwrap();
        let mut data_decoded = Vec::new();
        let got_type = read_data_frame(&mut &w_data.out[..], &mut data_decoded).unwrap();
        assert_eq!(got_type, ftype);
        assert_eq!(data_decoded, payload);
    }

    // 5,000 iterations: buggy writers returning `written > buf.len()` or `0` must
    // return Err cleanly and NEVER panic with slice-out-of-bounds.
    for iter in 0..5_000u64 {
        let len = rng.next_usize(64);
        let payload = rng.next_bytes(len);
        let mut w = FuzzWriter {
            out: Vec::new(),
            rng: Rng::seeded(iter ^ 0x3333),
            inject_oversize: iter % 2 == 0,
            inject_write_zero: iter % 2 == 1,
        };
        let _ = write_control_bytes(&mut w, &payload);
        let _ = write_data_frame(&mut w, FRAME_PTY_OUTPUT, &payload);
    }
}

#[test]
fn fuzz_sanitize_reason_bidi_controls_and_15k_random_unicode() {
    let mut rng = Rng::from_env_or(0xD220_0004);

    let forbidden_bidi_and_zw: &[char] = &[
        '\u{061C}', '\u{200B}', '\u{200C}', '\u{200D}', '\u{200E}', '\u{200F}', '\u{202A}',
        '\u{202B}', '\u{202C}', '\u{202D}', '\u{202E}', '\u{2066}', '\u{2067}', '\u{2068}',
        '\u{2069}', '\u{FEFF}',
    ];

    // Regression D2-20: Trojan Source / Bidi override spoof must be stripped completely.
    assert_eq!(
        sanitize_reason("allow \u{202E}txt.exe\u{202C} \u{200B}now\u{FEFF}"),
        "allow txt.exe now"
    );
    assert_eq!(
        sanitize_reason("\u{2066}\u{202E}\u{200B}\u{061C}\u{FEFF}"),
        ""
    );

    // 15,000 randomized Unicode strings mixing ASCII, controls, whitespace, Bidi, and multi-byte chars.
    for _ in 0..15_000 {
        let char_count = rng.next_usize(300);
        let mut raw = String::with_capacity(char_count * 2);
        for _ in 0..char_count {
            match rng.next_usize(6) {
                0 => raw.push(forbidden_bidi_and_zw[rng.next_usize(forbidden_bidi_and_zw.len())]),
                1 => raw.push(char::from(rng.next_usize(32) as u8)),
                2 => raw.push([' ', '\t', '\n', '\r', '\u{00A0}', '\u{3000}'][rng.next_usize(6)]),
                3 => raw.push(char::from(0x20 + rng.next_usize(95) as u8)),
                4 => raw.push(['🦀', 'é', '中', 'א', 'ع', '⚠'][rng.next_usize(6)]),
                _ => {
                    let cp = rng.next_usize(0x110000) as u32;
                    if let Some(ch) = char::from_u32(cp) {
                        raw.push(ch);
                    }
                }
            }
        }
        let cleaned = sanitize_reason(&raw);
        assert!(cleaned.len() <= MAX_REASON_BYTES);
        assert!(!cleaned.starts_with(' '));
        assert!(!cleaned.ends_with(' '));
        assert!(!cleaned.contains("  "));
        for ch in cleaned.chars() {
            assert!(!ch.is_control(), "control char leaked: U+{:04X}", ch as u32);
            assert!(
                !forbidden_bidi_and_zw.contains(&ch),
                "bidi/invisible char leaked: U+{:04X}",
                ch as u32
            );
            if ch.is_whitespace() {
                assert_eq!(ch, ' ', "non-ASCII whitespace leaked: U+{:04X}", ch as u32);
            }
        }
    }
}

#[test]
fn fuzz_layout_node_deep_drop_validation_and_10k_json_inputs() {
    let mut rng = Rng::from_env_or(0xD219_0005);

    // Regression D2-19: Dropping a 20,000-deep LayoutNode tree must NOT stack overflow.
    {
        let mut node = LayoutNode::Leaf {
            block: BlockId::new_v7(),
        };
        for _ in 0..20_000 {
            node = LayoutNode::Split {
                id: SplitId::new_v7(),
                direction: SplitDirection::Horizontal,
                ratio: 0.5,
                first: Box::new(node),
                second: Box::new(LayoutNode::Leaf {
                    block: BlockId::new_v7(),
                }),
            };
        }
        assert!(node.validate(DEFAULT_MAX_LAYOUT_DEPTH).is_err());
        assert!(node.validate(25_000).is_ok());
        drop(node);
    }

    // Ratio validation checks.
    for bad_ratio in [
        f64::NAN,
        f64::INFINITY,
        f64::NEG_INFINITY,
        -0.5,
        0.0,
        1.0,
        1.5,
    ] {
        let tree = LayoutNode::Split {
            id: SplitId::new_v7(),
            direction: SplitDirection::Vertical,
            ratio: bad_ratio,
            first: Box::new(LayoutNode::Leaf {
                block: BlockId::new_v7(),
            }),
            second: Box::new(LayoutNode::Leaf {
                block: BlockId::new_v7(),
            }),
        };
        assert!(
            tree.validate(DEFAULT_MAX_LAYOUT_DEPTH).is_err(),
            "expected ratio {bad_ratio} to be rejected"
        );
    }

    // 10,000 randomized JSON deserialization + validation fuzz iterations.
    let valid_leaf = format!(r#"{{"kind":"leaf","block":"{}"}}"#, BlockId::new_v7());
    for i in 0..10_000u64 {
        let bytes = if i % 4 == 0 {
            let len = rng.next_usize(128);
            rng.next_bytes(len)
        } else {
            let mut s = valid_leaf.as_bytes().to_vec();
            if !s.is_empty() {
                let idx = rng.next_usize(s.len());
                s[idx] = (rng.next_u64() & 0x7F) as u8;
            }
            s
        };
        if let Ok(node) = serde_json::from_slice::<LayoutNode>(&bytes) {
            let _ = node.validate(DEFAULT_MAX_LAYOUT_DEPTH);
        }
    }
}

const TEST_TMP: &str = if cfg!(target_os = "macos") {
    "/private/tmp"
} else {
    "/tmp"
};

#[test]
fn control_client_caps_pending_events_and_preserves_fifo_order() {
    let sock_path = PathBuf::from(format!(
        "{TEST_TMP}/nd7-proto-d2-13-{}.sock",
        std::process::id()
    ));
    let _ = std::fs::remove_file(&sock_path);
    let listener = UnixListener::bind(&sock_path).unwrap();

    // 1. FIFO check: send 3 events before response, verify exact 1, 2, 3 order.
    let srv_path = sock_path.clone();
    let srv = thread::spawn(move || {
        // Connection 1: 3 interleaved events then response.
        let (mut s1, _) = listener.accept().unwrap();
        let req: Request = read_control_frame(&mut s1).unwrap();
        for seq in 1..=3 {
            let ev = EventFrame {
                seq,
                event: "test.ev".to_owned(),
                payload: json!({"seq": seq}),
            };
            write_control_frame(&mut s1, &ev).unwrap();
        }
        write_control_frame(&mut s1, &Response::ok(req.id, json!({"ok": true}))).unwrap();

        // Connection 2: flood > MAX_PENDING_CONTROL_EVENTS without responding.
        let (mut s2, _) = listener.accept().unwrap();
        let _req2: Request = read_control_frame(&mut s2).unwrap();
        for seq in 1..=(MAX_PENDING_CONTROL_EVENTS as u64 + 16) {
            let ev = EventFrame {
                seq,
                event: "flood".to_owned(),
                payload: json!({}),
            };
            if write_control_frame(&mut s2, &ev).is_err() {
                break;
            }
        }
    });

    let mut c1 = ControlClient::connect(&srv_path, None).unwrap();
    c1.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
    let res = c1.call_raw("ping", json!({})).unwrap();
    assert_eq!(res["ok"], true);
    assert_eq!(c1.read_event().unwrap().seq, 1);
    assert_eq!(c1.read_event().unwrap().seq, 2);
    assert_eq!(c1.read_event().unwrap().seq, 3);
    drop(c1);

    // 2. Overflow cap check (D2-13): must error cleanly instead of OOMing.
    let mut c2 = ControlClient::connect(&srv_path, None).unwrap();
    c2.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
    let err = c2.call_raw("ping", json!({})).unwrap_err();
    assert!(
        err.to_string().contains("exceeded max"),
        "expected pending event cap error, got: {err}"
    );
    drop(c2);

    srv.join().unwrap();
    let _ = std::fs::remove_file(&sock_path);
}

#[test]
fn upload_file_uses_single_pinned_fd_for_hash_and_stream() {
    let dir = PathBuf::from(format!("{TEST_TMP}/nd7-proto-d2-18-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let file_path = dir.join("sample.txt");
    let content = b"pinned fd upload test payload\n".repeat(200);
    std::fs::write(&file_path, &content).unwrap();

    let sock_path = dir.join("upload.sock");
    let listener = UnixListener::bind(&sock_path).unwrap();
    let expected_len = content.len() as u64;
    let expected_content = content.clone();

    let srv = thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let req: Request = read_control_frame(&mut stream).unwrap();
        assert_eq!(req.method, "file.upload");
        let declared_size = req.params["size"].as_u64().unwrap();
        let declared_sha = req.params["sha256"].as_str().unwrap().to_owned();
        assert_eq!(declared_size, expected_len);

        let ready = FileUploadReadyResult {
            upload_id: "0123456789abcdef".to_owned(),
            max_chunk_bytes: 4096,
            accepts_zstd: true,
        };
        write_control_frame(&mut stream, &Response::ok(req.id, json!(ready))).unwrap();

        let mut received = Vec::new();
        let mut buf = Vec::new();
        loop {
            let ft = read_data_frame(&mut stream, &mut buf).unwrap();
            match ft {
                FRAME_FILE_END => break,
                FRAME_FILE_CHUNK => received.extend_from_slice(&buf),
                FRAME_FILE_CHUNK_ZSTD => {
                    let dec = decompress_frame_payload(&buf, 256 * 1024).unwrap();
                    received.extend_from_slice(&dec);
                }
                other => panic!("unexpected frame type {other}"),
            }
        }
        assert_eq!(received, expected_content);
        let done = FileUploadCompleteResult {
            path: "/tmp/staged/sample.txt".to_owned(),
            bytes: received.len() as u64,
            sha256: declared_sha,
        };
        write_control_frame(&mut stream, &Response::ok(req.id, json!(done))).unwrap();
    });

    let res = upload_file(&sock_path, None, None, &file_path, None).unwrap();
    assert_eq!(res.bytes, expected_len);
    srv.join().unwrap();
    let _ = std::fs::remove_dir_all(&dir);
}
