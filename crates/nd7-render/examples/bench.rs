//! `nd7-render` performance suite: every measurement goes through the renderer.
//!
//! ```sh
//! cargo run -p nd7-render --release --example bench -- [group] [--json out.json]
//! cargo run -p nd7-render --release --example bench -- compare base.json new.json
//! ```
//!
//! Groups: `ingest`, `frame`, `startup`, `idle`, `scrollback`, `panes`. With no
//! group the suite runs all of them. `--runs N` sets the ingest repeat count
//! (default 5), `--iters N` the measured frame-group iterations (default 200).
//!
//! Every surface starts with DEC mode 2027 (grapheme clustering) enabled, so
//! emoji sequences and base+mark clusters occupy one cell and the numbers stay
//! comparable once the app turns that mode on by default.
//!
//! Frames are timed on the GPU with timestamp queries. `wait_gpu_idle` is not
//! a GPU measurement: `wgpu-hal`'s Metal backend polls the command buffer with
//! a 1 ms `thread::sleep` between checks, so any wait that is not already
//! satisfied costs one sleep tick. The suite reports both, and keeps the wait
//! out of the ingest throughput.

use std::collections::BTreeMap;
use std::process::Command;
use std::sync::Arc;
use std::time::Instant;

use nd7_render::atlas::GlyphAtlas;
use nd7_render::context::RenderContext;
use nd7_render::font::FontEngine;
use nd7_render::gpu::GpuRenderer;
use nd7_render::surface::{NullHost, Surface, SurfaceConfig};

/// Every metric the suite produces, keyed by a stable name.
type Metrics = BTreeMap<String, f64>;

const FONT_SIZE_PT: f32 = 13.0;

/// Logical padding around the grid. Mirrors `DEFAULT_PADDING_PT` in
/// `surface.rs`; [`surface_for`] asserts the grid it produces.
const PADDING_PT: f32 = 8.0;

/// Enable grapheme clustering before anything else reaches the grid.
const MODE_2027: &[u8] = b"\x1b[?2027h";

/// Stream size per ingest preset, matching libnd7term's throughput benchmark.
const STREAM_BYTES: usize = 16 * 1024 * 1024;

/// Chunk size a PTY read delivers.
const CHUNK_BYTES: usize = 64 * 1024;

/// Grids the suite measures, as (columns, rows).
const GRIDS: [(u16, u16); 2] = [(80, 24), (200, 50)];

/// Flag threshold for `compare`, in percent.
///
/// Measured from three back-to-back suite runs on an M1 Pro that shared the
/// machine with other builds. Between the two settled runs the median spread
/// was 7% for `build_p50`, 16% for `encode_p50`, 3% for ingest throughput and
/// 0.3% for `gpu_wait_p50`, and the rect and glyph counts did not move at all;
/// 20% covers all of those. The p95 metrics moved by up to 110%, so a flag on
/// one of those is a hint to rerun, not a regression.
const NOISE_PCT: f64 = 20.0;

// --- shared helpers ---------------------------------------------------------

/// xorshift64 PRNG, copied from libnd7term's `benches/throughput.rs` so the
/// shared corpora come out byte-identical.
struct Rng(u64);

impl Rng {
    fn new(seed: u64) -> Self {
        Self(seed)
    }

    fn next_u64(&mut self) -> u64 {
        let mut x = self.0;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        self.0 = x;
        x
    }

    fn range(&mut self, upper: usize) -> usize {
        (self.next_u64() as usize) % upper
    }
}

fn percentile(sorted: &[f64], p: f64) -> f64 {
    if sorted.is_empty() {
        return 0.0;
    }
    let idx = ((sorted.len() - 1) as f64 * p).round() as usize;
    sorted[idx.min(sorted.len() - 1)]
}

fn mean(values: &[f64]) -> f64 {
    if values.is_empty() {
        return 0.0;
    }
    values.iter().sum::<f64>() / values.len() as f64
}

fn sorted(mut values: Vec<f64>) -> Vec<f64> {
    values.sort_by(f64::total_cmp);
    values
}

/// Run a command and return its trimmed stdout, or `"unknown"` if it fails.
fn probe(program: &str, args: &[&str]) -> String {
    Command::new(program)
        .args(args)
        .output()
        .ok()
        .filter(|o| o.status.success())
        .map_or_else(
            || "unknown".to_owned(),
            |o| String::from_utf8_lossy(&o.stdout).trim().to_owned(),
        )
}

/// Current resident set size of this process, in bytes.
///
/// `libc` deprecates its mach port in favour of the `mach2` crate, which this
/// one metric does not justify as a dependency.
#[cfg(target_os = "macos")]
#[allow(deprecated)]
fn rss_bytes() -> u64 {
    let mut info = std::mem::MaybeUninit::<libc::mach_task_basic_info>::zeroed();
    let mut count = libc::MACH_TASK_BASIC_INFO_COUNT;
    // SAFETY: `info` is a zeroed, correctly sized `mach_task_basic_info` and
    // `count` holds its length in 32-bit words, which is what `task_info`
    // expects for the `MACH_TASK_BASIC_INFO` flavor.
    let rc = unsafe {
        libc::task_info(
            libc::mach_task_self_,
            libc::MACH_TASK_BASIC_INFO,
            info.as_mut_ptr().cast(),
            &mut count,
        )
    };
    assert_eq!(rc, libc::KERN_SUCCESS, "task_info failed");
    // SAFETY: `task_info` succeeded, so it filled the struct.
    unsafe { info.assume_init() }.resident_size
}

/// Current resident set size of this process, in bytes.
///
/// Off macOS there is no mach task info; `ru_maxrss` (KiB on Linux) is the
/// closest stand-in. The suite is only ever run on macOS, but CI lints this
/// example on Linux too.
#[cfg(not(target_os = "macos"))]
fn rss_bytes() -> u64 {
    let mut usage = std::mem::MaybeUninit::<libc::rusage>::zeroed();
    // SAFETY: `usage` is a zeroed, correctly sized `rusage`.
    let rc = unsafe { libc::getrusage(libc::RUSAGE_SELF, usage.as_mut_ptr()) };
    assert_eq!(rc, 0, "getrusage failed");
    // SAFETY: `getrusage` succeeded, so it filled the struct.
    (unsafe { usage.assume_init() }.ru_maxrss as u64) * 1024
}

/// Create a headless surface whose grid is exactly `cols` x `rows`, with
/// grapheme clustering on and GPU timestamps recording.
///
/// The frame it renders here costs a millisecond and buys two guarantees: a
/// GPU adapter answered, and its timestamp queries work. Without the check a
/// run could quietly report CPU-only numbers.
fn surface_for(cols: u16, rows: u16, scale: f32) -> Surface {
    let metrics = FontEngine::new(FONT_SIZE_PT, scale, None).metrics();
    let pad = (PADDING_PT * scale).round();
    let cw = metrics.width_px.round().max(1.0);
    let ch = metrics.height_px.round().max(1.0);
    let mut surface = Surface::new_headless_timed(
        SurfaceConfig {
            width_px: (f32::from(cols) * cw + pad * 2.0) as u32,
            height_px: (f32::from(rows) * ch + pad * 2.0) as u32,
            scale_factor: scale,
            font_size_pt: FONT_SIZE_PT,
            ..SurfaceConfig::default()
        },
        Box::new(NullHost),
    );
    let grid = surface.cell_grid_size();
    assert_eq!(
        (grid.cols, grid.rows),
        (cols, rows),
        "surface sized from cell metrics must give exactly the target grid"
    );
    surface.feed(MODE_2027);
    surface.render(true).expect("render failed");
    surface.wait_gpu_idle();
    assert!(
        surface.last_gpu_timestamp_us().is_some(),
        "no GPU adapter with TIMESTAMP_QUERY; the suite would measure the CPU alone"
    );
    surface
}

// --- corpora ----------------------------------------------------------------

/// Arabic fragments with the number of grid cells each occupies. Harakat join
/// their base cell under mode 2027; the lam-alef pair stays two cells.
const ARABIC: &[(&str, u16)] = &[
    ("مَرْحَبًا", 5),
    (" ", 1),
    ("بِالْعَالَم", 7),
    (" ", 1),
    ("لا", 2),
    (" ", 1),
    ("كِتَاب", 4),
    (" ", 1),
    ("٠١٢٣٤٥٦٧٨٩", 10),
    (" ", 1),
    ("بَرْمَجَة", 5),
    (" ", 1),
    ("طَرَفِيَّة", 5),
    (" ", 1),
    ("0123456789", 10),
    (" ", 1),
    ("اللُّغَة", 5),
    (" ", 1),
    ("سَلَام", 4),
    (" ", 1),
];

/// Mixed-script fragments with the number of grid cells each occupies: East
/// Asian wide characters and emoji sequences take two, SGR escapes take none.
const MIXED: &[(&str, u16)] = &[
    ("\x1b[38;5;203m", 0),
    ("ls", 2),
    (" -la ", 5),
    ("مَرْحَبًا", 5),
    (" ", 1),
    ("\x1b[1;38;5;75m", 0),
    ("שָׁלוֹם", 4),
    (" ", 1),
    ("日本語", 6),
    (" ", 1),
    ("\x1b[0m", 0),
    ("👩‍💻", 2),
    ("👍🏽", 2),
    ("🇸🇦", 2),
    (" ", 1),
    ("\x1b[38;2;120;200;160m", 0),
    ("cafe\u{301}", 4),
    (" ", 1),
    ("テスト", 6),
    (" ", 1),
    ("→", 1),
    ("42", 2),
    (" ", 1),
    ("\x1b[0m", 0),
];

/// Check every hardcoded fragment width against the VT core: feed the fragment
/// at column 0 with mode 2027 on and see where the cursor lands.
///
/// A width that is too small wraps rows and shifts every frame-group number,
/// quietly. This makes it fail instead.
fn check_fragment_widths() {
    let mut surface = surface_for(80, 24, 2.0);
    for (text, width) in ARABIC.iter().chain(MIXED) {
        surface.feed(b"\x1b[2J\x1b[1;1H");
        surface.feed(text.as_bytes());
        let advanced = surface.terminal().cursor_x();
        assert_eq!(
            advanced, *width,
            "fragment {text:?} advances {advanced} cells, not the {width} it claims"
        );
    }
}

/// Fill `cols` cells from `fragments`, starting at `tick` so consecutive calls
/// shift the text. Cells a fragment cannot fill are padded with ASCII that
/// varies with `tick`, so every cell of the row changes between frames.
fn fill_cells(fragments: &[(&str, u16)], cols: u16, tick: usize, out: &mut Vec<u8>) {
    let mut filled = 0u16;
    let mut i = tick;
    while filled < cols {
        let (text, width) = fragments[i % fragments.len()];
        if filled + width <= cols {
            out.extend_from_slice(text.as_bytes());
            filled += width;
        } else {
            out.push(b'!' + ((i + tick) % 90) as u8);
            filled += 1;
        }
        i += 1;
    }
}

/// A deterministic VT stream of `target_bytes` for the ingest group.
///
/// `ascii`, `sgr` and `cjk` are copied from libnd7term's
/// `benches/throughput.rs`, PRNG seeds included, so renderer throughput can be
/// read against the VT-core throughput on the same bytes.
fn corpus(preset: &str, target_bytes: usize) -> Vec<u8> {
    let mut out = Vec::with_capacity(target_bytes + 256);
    match preset {
        "ascii" => {
            let line =
                b"The quick brown fox jumps over the lazy dog 0123456789 !@#$%^&*()_+-=[]{}\r\n";
            while out.len() < target_bytes {
                out.extend_from_slice(line);
            }
        }
        "sgr" => {
            let mut rng = Rng::new(0x5347_525F_0001);
            let mut col = 0usize;
            while out.len() < target_bytes {
                let fg = 30 + rng.range(8);
                let bg = 40 + rng.range(8);
                let bold = rng.range(2);
                out.extend_from_slice(format!("\x1b[{bold};{fg};{bg}m").as_bytes());
                let ch = b'a' + rng.range(26) as u8;
                out.push(ch);
                col += 1;
                if col == 72 {
                    out.extend_from_slice(b"\x1b[0m\r\n");
                    col = 0;
                }
            }
        }
        "cjk" => {
            let line = "日本語テキスト処理と絵文字🦀😀🚀のベンチマーク行です。\r\n".as_bytes();
            while out.len() < target_bytes {
                out.extend_from_slice(line);
            }
        }
        "arabic" | "mixed" => {
            let fragments = if preset == "arabic" { ARABIC } else { MIXED };
            let mut tick = 0usize;
            while out.len() < target_bytes {
                fill_cells(fragments, 72, tick, &mut out);
                out.extend_from_slice(b"\x1b[0m\r\n");
                tick += 1;
            }
        }
        _ => unreachable!("unknown preset {preset}"),
    }
    out.truncate(target_bytes);
    out
}

/// `count` lines of syntax-coloured, multi-script source-like output.
fn source_lines(count: usize) -> Vec<u8> {
    const TEMPLATES: [&str; 8] = [
        "\x1b[34mfn\x1b[0m \x1b[32mprocess_chunk_{n}\x1b[0m(buf: &[\x1b[33mu8\x1b[0m]) -> \x1b[33musize\x1b[0m {{\r\n",
        "    \x1b[34mlet\x1b[0m \x1b[34mmut\x1b[0m count = \x1b[35m{n}\x1b[0m; \x1b[90m// عَدَّاد الخلايا\x1b[0m\r\n",
        "    \x1b[34mfor\x1b[0m &b \x1b[34min\x1b[0m buf {{\r\n",
        "        \x1b[34mif\x1b[0m b >= \x1b[35m0x20\x1b[0m && b < \x1b[35m0x7F\x1b[0m {{ count += \x1b[35m1\x1b[0m; }}\r\n",
        "    }}\r\n",
        "    \x1b[36mprintln!\x1b[0m(\x1b[31m\"日本語 {n} שָׁלוֹם 🎉\"\x1b[0m);\r\n",
        "    count\r\n",
        "}}\r\n",
    ];
    let mut out = Vec::with_capacity(count * 64);
    for n in 0..count {
        out.extend_from_slice(
            TEMPLATES[n % TEMPLATES.len()]
                .replace("{n}", &n.to_string())
                .as_bytes(),
        );
    }
    out
}

// --- frame-group content ----------------------------------------------------

#[derive(Clone, Copy)]
enum Content {
    Ascii,
    Sgr256,
    Truecolor,
    Arabic,
    Mixed,
    Box,
}

impl Content {
    const ALL: [Self; 6] = [
        Self::Ascii,
        Self::Sgr256,
        Self::Truecolor,
        Self::Arabic,
        Self::Mixed,
        Self::Box,
    ];

    fn label(self) -> &'static str {
        match self {
            Self::Ascii => "ascii",
            Self::Sgr256 => "sgr-256",
            Self::Truecolor => "truecolor",
            Self::Arabic => "arabic",
            Self::Mixed => "mixed",
            Self::Box => "box",
        }
    }
}

/// Box drawing, block elements and Powerline separators, one cell each: the
/// characters a status line or a TUI frame is built from.
const BOX_GLYPHS: [char; 24] = [
    '\u{2500}', '\u{2502}', '\u{250C}', '\u{2510}', '\u{2514}', '\u{2518}', '\u{251C}', '\u{2524}',
    '\u{252C}', '\u{2534}', '\u{253C}', '\u{2550}', '\u{2551}', '\u{256D}', '\u{2571}', '\u{2580}',
    '\u{2584}', '\u{2588}', '\u{258C}', '\u{2592}', '\u{2596}', '\u{E0B0}', '\u{E0B1}', '\u{E0B2}',
];

/// Append one screen row of `content` at `row` (0-based), filling `cols`
/// cells. `tick` shifts the text so every cell changes between frames.
fn paint_row(content: Content, row: u16, cols: u16, tick: usize, out: &mut Vec<u8>) {
    out.extend_from_slice(format!("\x1b[{};1H", row + 1).as_bytes());
    let r = usize::from(row);
    match content {
        Content::Ascii => {
            for c in 0..usize::from(cols) {
                out.push(b'!' + ((r + c + tick) % 90) as u8);
            }
        }
        Content::Sgr256 => {
            for c in 0..usize::from(cols) {
                let fg = 16 + ((r * 7 + c * 3 + tick) % 216);
                let bg = if c % 8 == 0 { 235 } else { 233 };
                let ch = (b'!' + ((r + c + tick) % 90) as u8) as char;
                out.extend_from_slice(format!("\x1b[38;5;{fg};48;5;{bg}m{ch}").as_bytes());
            }
        }
        Content::Truecolor => {
            for c in 0..usize::from(cols) {
                let rv = (c * 2 + tick) % 255;
                let gv = (r * 4 + tick) % 255;
                let bv = ((r + c) * 3 + tick) % 255;
                let ch = (b'!' + ((r * 3 + c + tick) % 90) as u8) as char;
                out.extend_from_slice(format!("\x1b[38;2;{rv};{gv};{bv}m{ch}").as_bytes());
            }
        }
        Content::Arabic => fill_cells(ARABIC, cols, r + tick, out),
        Content::Mixed => fill_cells(MIXED, cols, r + tick, out),
        Content::Box => {
            let mut utf8 = [0u8; 4];
            for c in 0..usize::from(cols) {
                let ch = BOX_GLYPHS[(r + c + tick) % BOX_GLYPHS.len()];
                out.extend_from_slice(ch.encode_utf8(&mut utf8).as_bytes());
            }
        }
    }
    out.extend_from_slice(b"\x1b[0m");
}

// --- ingest -----------------------------------------------------------------

fn run_ingest(metrics: &mut Metrics, runs: usize) {
    println!(
        "== ingest == {} MiB per preset in {} KiB chunks, feed + frame build per chunk, {runs} runs, scale 2.0",
        STREAM_BYTES / (1024 * 1024),
        CHUNK_BYTES / 1024,
    );
    println!(
        "   the clock stops before `wait_gpu_idle`, which on Metal costs a 1 ms sleep tick \
         whatever the GPU did"
    );
    println!(
        "{:<30} | {:>10} | {:>10} | {:>7} | {:>10} | {:>11}",
        "case", "best MiB/s", "mean MiB/s", "frames", "feed share", "build share"
    );

    let stream_mib = STREAM_BYTES as f64 / (1024.0 * 1024.0);
    for (cols, rows) in GRIDS {
        for preset in ["ascii", "sgr", "cjk", "arabic", "mixed"] {
            let data = corpus(preset, STREAM_BYTES);
            let mut rates = Vec::with_capacity(runs);
            let mut feed_shares = Vec::with_capacity(runs);
            let mut build_shares = Vec::with_capacity(runs);
            let mut frames = 0u64;

            for _ in 0..runs {
                let mut surface = surface_for(cols, rows, 2.0);
                let mut feed_s = 0.0f64;
                let mut build_s = 0.0f64;
                frames = 0;
                for chunk in data.chunks(CHUNK_BYTES) {
                    let t0 = Instant::now();
                    surface.feed(chunk);
                    let t1 = Instant::now();
                    if surface.render(false).expect("render failed") {
                        frames += 1;
                    }
                    let t2 = Instant::now();
                    feed_s += (t1 - t0).as_secs_f64();
                    build_s += (t2 - t1).as_secs_f64();
                    // Outside the clock: it only keeps submissions from piling up.
                    surface.wait_gpu_idle();
                }
                let total_s = feed_s + build_s;
                rates.push(stream_mib / total_s);
                feed_shares.push(feed_s / total_s * 100.0);
                build_shares.push(build_s / total_s * 100.0);
            }

            let best = rates.iter().copied().fold(f64::MIN, f64::max);
            let case = format!("{cols}x{rows}@2x/{preset}");
            println!(
                "{case:<30} | {best:>10.1} | {:>10.1} | {frames:>7} | {:>9.1}% | {:>10.1}%",
                mean(&rates),
                mean(&feed_shares),
                mean(&build_shares),
            );
            let key = format!("ingest/{case}");
            metrics.insert(format!("{key}/mibps_best"), best);
            metrics.insert(format!("{key}/mibps_mean"), mean(&rates));
            metrics.insert(format!("{key}/feed_share_pct"), mean(&feed_shares));
            metrics.insert(format!("{key}/build_share_pct"), mean(&build_shares));
            metrics.insert(format!("{key}/frames"), frames as f64);
        }
    }
    println!();
}

// --- frame ------------------------------------------------------------------

#[derive(Clone, Copy)]
enum Update {
    Full,
    OneLine,
    Unchanged,
}

impl Update {
    const ALL: [Self; 3] = [Self::Full, Self::OneLine, Self::Unchanged];

    fn label(self) -> &'static str {
        match self {
            Self::Full => "full",
            Self::OneLine => "one-line",
            Self::Unchanged => "unchanged",
        }
    }
}

fn run_frame(metrics: &mut Metrics, iters: usize) {
    println!(
        "== frame == 10 warmup + {iters} measured iterations on a fresh surface per case; \
         `full` rewrites every cell, `one-line` one row per frame, `unchanged` forces a frame \
         on a still grid"
    );
    println!(
        "   `gpu` is the render pass timed by GPU timestamps; `wait` is `wait_gpu_idle`, which \
         on Metal costs a 1 ms sleep tick whatever the GPU did"
    );
    println!(
        "{:<44} | {:>9} {:>9} | {:>9} {:>9} | {:>7} {:>7} | {:>9} {:>9} | {:>6} {:>7}",
        "case",
        "build p50",
        "p95",
        "encode p50",
        "p95",
        "gpu p50",
        "p95",
        "wait p50",
        "p95",
        "rects",
        "glyphs"
    );

    for (cols, rows) in GRIDS {
        for scale in [1.0f32, 2.0] {
            for update in Update::ALL {
                for content in Content::ALL {
                    let mut surface = surface_for(cols, rows, scale);
                    let mut buf = Vec::new();
                    for r in 0..rows {
                        paint_row(content, r, cols, 0, &mut buf);
                    }
                    surface.feed(&buf);

                    // `unchanged` is the only case whose grid is clean, so it is
                    // the only one that needs `render(true)`.
                    let force = matches!(update, Update::Unchanged);
                    let mut per_iter = |surface: &mut Surface, tick: usize| {
                        buf.clear();
                        match update {
                            Update::Full => {
                                for r in 0..rows {
                                    paint_row(content, r, cols, tick, &mut buf);
                                }
                            }
                            Update::OneLine => {
                                paint_row(
                                    content,
                                    (tick % usize::from(rows)) as u16,
                                    cols,
                                    tick,
                                    &mut buf,
                                );
                            }
                            Update::Unchanged => {}
                        }
                        surface.feed(&buf);
                    };

                    for tick in 0..10 {
                        per_iter(&mut surface, tick);
                        assert!(surface.render(force).expect("render failed"));
                        surface.wait_gpu_idle();
                    }

                    let mut build_us = Vec::with_capacity(iters);
                    let mut encode_us = Vec::with_capacity(iters);
                    let mut wait_us = Vec::with_capacity(iters);
                    let mut gpu_us = Vec::with_capacity(iters);
                    for tick in 0..iters {
                        per_iter(&mut surface, tick + 10);
                        let t0 = Instant::now();
                        assert!(surface.render(force).expect("render failed"));
                        let t1 = Instant::now();
                        surface.wait_gpu_idle();
                        let t2 = Instant::now();
                        let build = surface.stats().last_build_us as f64;
                        build_us.push(build);
                        encode_us.push((t1 - t0).as_secs_f64() * 1e6 - build);
                        wait_us.push((t2 - t1).as_secs_f64() * 1e6);
                        gpu_us.push(
                            surface
                                .last_gpu_timestamp_us()
                                .expect("GPU timestamps unavailable"),
                        );
                    }

                    let build_us = sorted(build_us);
                    let encode_us = sorted(encode_us);
                    let wait_us = sorted(wait_us);
                    let gpu_us = sorted(gpu_us);
                    let stats = surface.stats();
                    let case = format!(
                        "{cols}x{rows}@{scale}x/{}/{}",
                        update.label(),
                        content.label()
                    );
                    println!(
                        "{case:<44} | {:>9.1} {:>9.1} | {:>9.1} {:>9.1} | {:>7.1} {:>7.1} | {:>9.1} {:>9.1} | {:>6} {:>7}",
                        percentile(&build_us, 0.50),
                        percentile(&build_us, 0.95),
                        percentile(&encode_us, 0.50),
                        percentile(&encode_us, 0.95),
                        percentile(&gpu_us, 0.50),
                        percentile(&gpu_us, 0.95),
                        percentile(&wait_us, 0.50),
                        percentile(&wait_us, 0.95),
                        stats.rects_drawn,
                        stats.glyphs_drawn,
                    );
                    let key = format!("frame/{case}");
                    metrics.insert(format!("{key}/build_p50_us"), percentile(&build_us, 0.50));
                    metrics.insert(format!("{key}/build_p95_us"), percentile(&build_us, 0.95));
                    metrics.insert(format!("{key}/encode_p50_us"), percentile(&encode_us, 0.50));
                    metrics.insert(format!("{key}/encode_p95_us"), percentile(&encode_us, 0.95));
                    metrics.insert(format!("{key}/gpu_p50_us"), percentile(&gpu_us, 0.50));
                    metrics.insert(format!("{key}/gpu_p95_us"), percentile(&gpu_us, 0.95));
                    metrics.insert(format!("{key}/gpu_wait_p50_us"), percentile(&wait_us, 0.50));
                    metrics.insert(format!("{key}/gpu_wait_p95_us"), percentile(&wait_us, 0.95));
                    metrics.insert(format!("{key}/rects"), f64::from(stats.rects_drawn));
                    metrics.insert(format!("{key}/glyphs"), f64::from(stats.glyphs_drawn));
                }
            }
        }
    }
    println!();
}

// --- startup ----------------------------------------------------------------

fn run_startup(metrics: &mut Metrics) {
    println!(
        "== startup == shader-cache warmth is out of this process's control, so \
         `GpuRenderer::new_offscreen` depends on the system pipeline cache"
    );
    println!("{:<42} | {:>9}", "step", "ms");

    let t0 = Instant::now();
    let fonts = FontEngine::new(FONT_SIZE_PT, 2.0, None);
    let font_ms = t0.elapsed().as_secs_f64() * 1e3;
    println!(
        "{:<42} | {font_ms:>9.2}   ({} faces, cell {}x{} px)",
        "FontEngine::new",
        fonts.loaded_font_count(),
        fonts.metrics().width_px,
        fonts.metrics().height_px,
    );
    metrics.insert("startup/font_engine_new_ms".to_owned(), font_ms);

    let mut atlas = GlyphAtlas::new();
    let t1 = Instant::now();
    let gpu_ok = GpuRenderer::new_offscreen(1600, 1000, &mut atlas).is_ok();
    let gpu_ms = t1.elapsed().as_secs_f64() * 1e3;
    println!(
        "{:<42} | {gpu_ms:>9.2}   (available={gpu_ok})",
        "GpuRenderer::new_offscreen"
    );
    metrics.insert("startup/gpu_offscreen_new_ms".to_owned(), gpu_ms);

    // One fresh surface per script: the ASCII frame warms the pipeline and the
    // atlas, so the timed frame is the cold cost of that script's fallback font.
    const SCRIPTS: [(&str, &str); 6] = [
        ("emoji", "🦀 🔥 🎉 🚀 👩‍💻 👍🏽 🇸🇦"),
        ("cjk", "日本語テキスト処理と中文测试"),
        ("arabic", "مَرْحَبًا بِالْعَالَم ٠١٢٣"),
        ("hebrew", "שָׁלוֹם עוֹלָם"),
        ("devanagari", "नमस्ते दुनिया"),
        ("thai", "สวัสดีชาวโลก"),
    ];
    for (name, sample) in SCRIPTS {
        let mut surface = surface_for(80, 24, 2.0);
        surface.feed(b"\x1b[1;1Hwarm ascii frame");
        assert!(surface.render(true).expect("render failed"));
        surface.wait_gpu_idle();

        surface.feed(format!("\x1b[2;1H{sample}").as_bytes());
        let t = Instant::now();
        assert!(surface.render(true).expect("render failed"));
        surface.wait_gpu_idle();
        let ms = t.elapsed().as_secs_f64() * 1e3;
        println!("{:<42} | {ms:>9.2}", format!("first cold frame / {name}"));
        metrics.insert(format!("startup/first_frame_{name}_ms"), ms);
    }
    println!();
}

// --- idle -------------------------------------------------------------------

fn run_idle(metrics: &mut Metrics) {
    let mut surface = surface_for(80, 24, 2.0);
    surface.feed(b"$ echo hello\r\nhello\r\n$ ");
    assert!(surface.render(true).expect("render failed"));
    surface.wait_gpu_idle();

    let iters = 10_000usize;
    let t = Instant::now();
    for _ in 0..iters {
        assert!(!surface.render(false).expect("render failed"));
    }
    let ns = t.elapsed().as_nanos() as f64 / iters as f64;

    println!("== idle == clean-frame `render(false)` over {iters} calls");
    println!("{:<42} | {ns:>9.1} ns/call\n", "clean frame");
    metrics.insert("idle/clean_frame_ns".to_owned(), ns);
}

// --- scrollback -------------------------------------------------------------

fn run_scrollback(metrics: &mut Metrics) {
    const LINES: usize = 100_000;
    let mib = |bytes: u64| bytes as f64 / (1024.0 * 1024.0);

    let mut surface = surface_for(200, 50, 2.0);
    let after_surface = mib(rss_bytes());

    let data = source_lines(LINES);
    let t = Instant::now();
    for chunk in data.chunks(CHUNK_BYTES) {
        surface.feed(chunk);
    }
    let feed_ms = t.elapsed().as_secs_f64() * 1e3;
    let after_feed = mib(rss_bytes());

    println!(
        "== scrollback == {LINES} lines ({:.1} MiB) of source-like multi-script text into a 200x50 \
         surface; RSS is process-wide, so run this group alone for a clean reading",
        mib(data.len() as u64)
    );
    println!("{:<42} | {:>9}", "step", "value");
    println!("{:<42} | {after_surface:>9.1} MiB", "RSS after surface");
    println!("{:<42} | {after_feed:>9.1} MiB", "RSS after feed");
    println!("{:<42} | {feed_ms:>9.1} ms\n", "feed time");

    metrics.insert("scrollback/rss_after_surface_mib".to_owned(), after_surface);
    metrics.insert("scrollback/rss_after_100k_lines_mib".to_owned(), after_feed);
    metrics.insert("scrollback/feed_100k_lines_ms".to_owned(), feed_ms);
}

// --- panes (multi-pane scaling, memory per extra pane, 9 streaming + 1 typing) ---

fn pane_surface_config(cols: u16, rows: u16, scale: f32) -> SurfaceConfig {
    let metrics = FontEngine::new(FONT_SIZE_PT, scale, None).metrics();
    let pad = (PADDING_PT * scale).round();
    let cw = metrics.width_px.round().max(1.0);
    let ch = metrics.height_px.round().max(1.0);
    SurfaceConfig {
        width_px: (f32::from(cols) * cw + pad * 2.0) as u32,
        height_px: (f32::from(rows) * ch + pad * 2.0) as u32,
        scale_factor: scale,
        font_size_pt: FONT_SIZE_PT,
        ..Default::default()
    }
}

fn run_panes(metrics: &mut Metrics, iters: usize) {
    const STREAMING_PANES: usize = 9;
    const TOTAL_PANES: usize = STREAMING_PANES + 1;
    const COLS: u16 = 80;
    const ROWS: u16 = 24;
    const SCALE: f32 = 2.0;
    const TICK_CHUNK_BYTES: usize = 2048;
    const WARMUP_TICKS: usize = 20;
    let measured_ticks = iters.max(1);
    let mib = |bytes: u64| bytes as f64 / (1024.0 * 1024.0);

    let cfg = pane_surface_config(COLS, ROWS, SCALE);
    let warm_line = "ls -la مَرْحَبًا 日本語 🦀\r\n";

    // 1. Create one shared RenderContext, attach pane 0, and warm its initial frame + fallback fonts.
    let ctx = RenderContext::new();
    let mut panes: Vec<Surface> = Vec::with_capacity(TOTAL_PANES);
    let mut p0 = Surface::new_headless_shared(Arc::clone(&ctx), cfg.clone(), Box::new(NullHost));
    p0.feed(MODE_2027);
    p0.feed(warm_line.as_bytes());
    assert!(p0.render(true).expect("pane 0 warmup render failed"));
    ctx.wait_gpu_idle();
    panes.push(p0);
    let rss_1 = mib(rss_bytes());

    // 2. Time creating 9 additional panes sharing `ctx` and measure incremental RSS per pane.
    let t_create = Instant::now();
    for i in 1..TOTAL_PANES {
        let mut p = Surface::new_headless_shared(Arc::clone(&ctx), cfg.clone(), Box::new(NullHost));
        p.feed(MODE_2027);
        p.feed(format!("pane {i}: {warm_line}").as_bytes());
        assert!(p.render(true).expect("pane warmup render failed"));
        panes.push(p);
    }
    ctx.wait_gpu_idle();
    let create_9_ms = t_create.elapsed().as_secs_f64() * 1e3;
    let rss_10 = mib(rss_bytes());
    let rss_per_extra = (rss_10 - rss_1).max(0.0) / STREAMING_PANES as f64;

    // 3. Idle cost across 9 clean background panes.
    for pane in &mut panes[..STREAMING_PANES] {
        let _ = pane.render(false).expect("idle settle failed");
    }
    const IDLE_TICKS: usize = 1_000;
    let t_idle = Instant::now();
    for tick in 0..IDLE_TICKS {
        for (pi, pane) in panes[..STREAMING_PANES].iter_mut().enumerate() {
            let drew = pane.render(false).expect("idle pane render failed");
            assert!(
                !drew,
                "idle pane {pi} unexpectedly redrew on tick {tick} (frames={})",
                pane.stats().frames_rendered
            );
        }
    }
    let idle_9_ns = t_idle.elapsed().as_nanos() as f64 / IDLE_TICKS as f64;

    // 4. 9 panes streaming (3 ASCII, 3 SGR, 3 mixed-script) while typing in pane 10.
    let stream_bytes = (WARMUP_TICKS + measured_ticks + 2) * TICK_CHUNK_BYTES;
    let ascii_stream = corpus("ascii", stream_bytes);
    let sgr_stream = corpus("sgr", stream_bytes);
    let mixed_stream = corpus("mixed", stream_bytes);
    let streams: [&[u8]; 3] = [&ascii_stream, &sgr_stream, &mixed_stream];

    let mut tick_us = Vec::with_capacity(measured_ticks);
    let mut focus_us = Vec::with_capacity(measured_ticks);

    for tick in 0..(WARMUP_TICKS + measured_ticks) {
        let off = tick * TICK_CHUNK_BYTES;
        let t_tick = Instant::now();
        for (i, pane) in panes[..STREAMING_PANES].iter_mut().enumerate() {
            let src = streams[i % streams.len()];
            pane.feed(&src[off..off + TICK_CHUNK_BYTES]);
            let _ = pane.render(false).expect("streaming pane render failed");
        }

        let t_focus = Instant::now();
        let focused = &mut panes[STREAMING_PANES];
        let ch = b'a' + (tick % 26) as u8;
        if tick > 0 && tick % 72 == 0 {
            focused.feed(b"\r\n");
        }
        focused.feed(&[ch]);
        let _ = focused.render(false).expect("focused pane render failed");
        let f_us = t_focus.elapsed().as_secs_f64() * 1e6;
        let total_us = t_tick.elapsed().as_secs_f64() * 1e6;

        if tick >= WARMUP_TICKS {
            tick_us.push(total_us);
            focus_us.push(f_us);
        }
    }
    ctx.wait_gpu_idle();

    let tick_sorted = sorted(tick_us);
    let focus_sorted = sorted(focus_us);
    let tick_p50 = percentile(&tick_sorted, 0.50);
    let tick_p95 = percentile(&tick_sorted, 0.95);
    let focus_p50 = percentile(&focus_sorted, 0.50);
    let focus_p95 = percentile(&focus_sorted, 0.95);
    let over_8ms = tick_sorted.iter().filter(|&&v| v > 8_333.0).count() as f64
        / tick_sorted.len() as f64
        * 100.0;

    println!(
        "== panes == {TOTAL_PANES} panes ({COLS}x{ROWS}@{SCALE:.0}x): {STREAMING_PANES} streaming \
         ({TICK_CHUNK_BYTES} B/tick each) + typing in pane {TOTAL_PANES}, {measured_ticks} ticks"
    );
    println!("{:<42} | {:>12}", "metric", "value");
    println!("{:<42} | {create_9_ms:>9.1} ms", "create 9 extra panes");
    println!("{:<42} | {rss_1:>8.1} MiB", "RSS after 1 pane");
    println!("{:<42} | {rss_10:>8.1} MiB", "RSS after 10 panes");
    println!(
        "{:<42} | {rss_per_extra:>8.2} MiB",
        "RSS per extra pane (target < 5 MiB)"
    );
    println!("{:<42} | {idle_9_ns:>9.1} ns", "idle 9 panes render(false)");
    println!(
        "{:<42} | {tick_p50:>9.1} us (p95 {tick_p95:.1} us)",
        "9 streaming + 1 focused tick"
    );
    println!(
        "{:<42} | {focus_p50:>9.1} us (p95 {focus_p95:.1} us)",
        "focused pane keystroke render"
    );
    println!(
        "{:<42} | {over_8ms:>10.1}%\n",
        "ticks over 8.33 ms (120 Hz budget)"
    );

    metrics.insert("panes/create_9_extra_ms".to_owned(), create_9_ms);
    metrics.insert("panes/rss_1_pane_mib".to_owned(), rss_1);
    metrics.insert("panes/rss_10_panes_mib".to_owned(), rss_10);
    metrics.insert("panes/rss_per_extra_pane_mib".to_owned(), rss_per_extra);
    metrics.insert("panes/idle_9_panes_ns".to_owned(), idle_9_ns);
    metrics.insert("panes/stream9_tick_p50_us".to_owned(), tick_p50);
    metrics.insert("panes/stream9_tick_p95_us".to_owned(), tick_p95);
    metrics.insert("panes/focused_pane_p50_us".to_owned(), focus_p50);
    metrics.insert("panes/focused_pane_p95_us".to_owned(), focus_p95);
    metrics.insert("panes/stream9_over_8ms_pct".to_owned(), over_8ms);
}

// --- JSON and compare -------------------------------------------------------

fn write_json(path: &str, metrics: &Metrics) {
    let doc = serde_json::json!({
        "commit": probe("git", &["rev-parse", "--short", "HEAD"]),
        "timestamp": probe("date", &["-u", "+%Y-%m-%dT%H:%M:%SZ"]),
        "cpu": probe("sysctl", &["-n", "machdep.cpu.brand_string"]),
        "memory_bytes": probe("sysctl", &["-n", "hw.memsize"]).parse::<u64>().ok(),
        "os": probe("uname", &["-sr"]),
        "rustc": probe("rustc", &["--version"]),
        "metrics": metrics,
    });
    let text = serde_json::to_string_pretty(&doc).expect("serialize results");
    std::fs::write(path, text + "\n").unwrap_or_else(|e| panic!("write {path}: {e}"));
    println!("wrote {path}");
}

fn read_metrics(path: &str) -> (serde_json::Value, Metrics) {
    let text = std::fs::read_to_string(path).unwrap_or_else(|e| panic!("read {path}: {e}"));
    let doc: serde_json::Value = serde_json::from_str(&text).expect("parse results JSON");
    let metrics = serde_json::from_value(doc["metrics"].clone()).expect("parse metrics object");
    (doc, metrics)
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum MetricPolarity {
    HigherIsBetter,
    LowerIsBetter,
    Diagnostic,
}

fn metric_polarity(key: &str) -> MetricPolarity {
    if key.ends_with("/mibps_best") || key.ends_with("/mibps_mean") {
        MetricPolarity::HigherIsBetter
    } else if key.ends_with("/feed_share_pct")
        || key.ends_with("/build_share_pct")
        || key.ends_with("/frames")
        || key.ends_with("_p95_us")
        || key.ends_with("_over_8ms_pct")
        || key == "panes/rss_1_pane_mib"
        || key == "panes/rss_10_panes_mib"
    {
        MetricPolarity::Diagnostic
    } else {
        MetricPolarity::LowerIsBetter
    }
}

fn run_compare(base_path: &str, new_path: &str, max_regression: Option<f64>) -> bool {
    let (base_doc, base) = read_metrics(base_path);
    let (new_doc, new) = read_metrics(new_path);
    let commit = |doc: &serde_json::Value| doc["commit"].as_str().unwrap_or("unknown").to_owned();
    println!(
        "base {base_path} ({})  ->  new {new_path} ({})",
        commit(&base_doc),
        commit(&new_doc)
    );
    if let Some(limit) = max_regression {
        println!(
            "gate: failing when any gated metric is more than {limit:.1}% worse \
             (diagnostic shares, frame counts and p95 tails are printed but not gated)"
        );
    } else {
        println!(
            "flagging changes beyond +/-{NOISE_PCT:.0}%: p50 timings, throughputs and counts settle \
             inside that run to run, p95 timings do not"
        );
    }
    println!(
        "{:<60} | {:>12} | {:>12} | {:>8}",
        "metric", "base", "new", "delta"
    );

    let mut gated = 0usize;
    let mut regressions: Vec<(String, f64, f64, f64)> = Vec::new();

    for (key, base_value) in &base {
        let Some(new_value) = new.get(key) else {
            continue;
        };
        let delta = if *base_value == 0.0 {
            0.0
        } else {
            (new_value - base_value) / base_value * 100.0
        };
        let flag = if let Some(limit) = max_regression {
            match metric_polarity(key) {
                MetricPolarity::Diagnostic => "",
                MetricPolarity::HigherIsBetter => {
                    gated += 1;
                    let worse = if *base_value == 0.0 { 0.0 } else { -delta };
                    if worse > limit {
                        regressions.push((key.clone(), *base_value, *new_value, worse));
                        " !! REGRESSION"
                    } else {
                        ""
                    }
                }
                MetricPolarity::LowerIsBetter => {
                    gated += 1;
                    let worse = if *base_value == 0.0 { 0.0 } else { delta };
                    if worse > limit {
                        regressions.push((key.clone(), *base_value, *new_value, worse));
                        " !! REGRESSION"
                    } else {
                        ""
                    }
                }
            }
        } else if delta.abs() > NOISE_PCT {
            " <<"
        } else {
            ""
        };
        println!("{key:<60} | {base_value:>12.2} | {new_value:>12.2} | {delta:>7.1}%{flag}");
    }

    let only = |a: &Metrics, b: &Metrics| -> Vec<String> {
        a.keys().filter(|k| !b.contains_key(*k)).cloned().collect()
    };
    for (label, keys) in [
        ("only in base", only(&base, &new)),
        ("only in new", only(&new, &base)),
    ] {
        if !keys.is_empty() {
            println!("\n{label} ({}):", keys.len());
            for key in keys {
                println!("  {key}");
            }
        }
    }

    if let Some(limit) = max_regression {
        println!();
        if regressions.is_empty() {
            println!("gate: PASS ({gated} gated metrics within {limit:.1}% regression limit)");
            true
        } else {
            println!(
                "gate: FAIL ({} of {gated} gated metrics regressed by more than {limit:.1}%):",
                regressions.len()
            );
            for (key, b, n, worse) in &regressions {
                println!("  {key}: {b:.2} -> {n:.2} ({worse:+.1}% worse)");
            }
            false
        }
    } else {
        true
    }
}

// --- entry point ------------------------------------------------------------

/// The value following the flag at `args[i]`.
fn arg_value(args: &[String], i: usize) -> &str {
    args.get(i + 1)
        .unwrap_or_else(|| panic!("{} needs a value", args[i]))
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.first().is_some_and(|a| a == "compare") {
        let mut max_regression: Option<f64> = None;
        let mut positional: Vec<&str> = Vec::new();
        let mut i = 1usize;
        while i < args.len() {
            if args[i] == "--max-regression" {
                max_regression = Some(
                    arg_value(&args, i)
                        .parse()
                        .expect("--max-regression needs a percentage number"),
                );
                i += 2;
            } else {
                positional.push(&args[i]);
                i += 1;
            }
        }
        assert_eq!(
            positional.len(),
            2,
            "usage: bench -- compare [--max-regression PCT] base.json new.json"
        );
        if !run_compare(positional[0], positional[1], max_regression) {
            std::process::exit(1);
        }
        return;
    }

    let mut group = "all";
    let mut json: Option<&str> = None;
    let mut runs = 5usize;
    let mut iters = 200usize;
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--json" => {
                json = Some(arg_value(&args, i));
                i += 2;
            }
            "--runs" => {
                runs = arg_value(&args, i).parse().expect("--runs needs a number");
                i += 2;
            }
            "--iters" => {
                iters = arg_value(&args, i).parse().expect("--iters needs a number");
                i += 2;
            }
            other => {
                group = other;
                i += 1;
            }
        }
    }
    assert!(
        matches!(
            group,
            "all" | "ingest" | "frame" | "startup" | "idle" | "scrollback" | "panes"
        ),
        "unknown group {group}; expected ingest, frame, startup, idle, scrollback, panes or none"
    );

    let selected = |name: &str| group == "all" || group == name;
    let mut metrics = Metrics::new();
    println!("=== nd7-render benchmark suite (release, mode 2027 on) ===\n");
    check_fragment_widths();
    if selected("ingest") {
        run_ingest(&mut metrics, runs);
    }
    if selected("frame") {
        run_frame(&mut metrics, iters);
    }
    if selected("startup") {
        run_startup(&mut metrics);
    }
    if selected("idle") {
        run_idle(&mut metrics);
    }
    if selected("scrollback") {
        run_scrollback(&mut metrics);
    }
    if selected("panes") {
        run_panes(&mut metrics, iters);
    }
    if let Some(path) = json {
        write_json(path, &metrics);
    }
}
