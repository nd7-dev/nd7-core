//! Spike S2 rendering microbenchmarks (CPU scene build + Metal offscreen GPU submit/wait).
//!
//! Run with: `cargo run -p nd7-render --release --example bench_s2`

use std::time::Instant;

use nd7_render::atlas::GlyphAtlas;
use nd7_render::font::FontEngine;
use nd7_render::gpu::GpuRenderer;
use nd7_render::surface::{NullHost, Surface, SurfaceConfig};

fn percentile(sorted: &[f64], p: f64) -> f64 {
    if sorted.is_empty() {
        return 0.0;
    }
    let idx = ((sorted.len() - 1) as f64 * p).round() as usize;
    sorted[idx.min(sorted.len() - 1)]
}

fn bench_frames(name: &str, surface: &mut Surface, mut per_iter: impl FnMut(&mut Surface, usize)) {
    // Warmup
    for i in 0..10 {
        per_iter(surface, i);
        let _ = surface.render(true);
        surface.wait_gpu_idle();
    }

    let iters = 200usize;
    let mut total_us = Vec::with_capacity(iters);
    let mut build_us = Vec::with_capacity(iters);
    let mut gpu_submit_us = Vec::with_capacity(iters);
    let mut gpu_wait_us = Vec::with_capacity(iters);

    for i in 0..iters {
        per_iter(surface, i + 10);
        let t0 = Instant::now();
        let _ = surface.render(true);
        let t_sub = Instant::now();
        surface.wait_gpu_idle();
        let t_done = Instant::now();

        let st = surface.stats();
        total_us.push((t_done - t0).as_secs_f64() * 1e6);
        build_us.push(st.last_build_us as f64);
        gpu_submit_us.push((t_sub - t0).as_secs_f64() * 1e6 - st.last_build_us as f64);
        gpu_wait_us.push((t_done - t_sub).as_secs_f64() * 1e6);
    }

    total_us.sort_by(f64::total_cmp);
    build_us.sort_by(f64::total_cmp);
    gpu_submit_us.sort_by(f64::total_cmp);
    gpu_wait_us.sort_by(f64::total_cmp);

    let st = surface.stats();
    println!(
        "{:<34} | build p50 {:6.1} us | submit p50 {:6.1} us | wait p50 {:6.1} us | total p50 {:6.1} us (p95 {:6.1} us) | rects {:4} glyphs {:5}",
        name,
        percentile(&build_us, 0.50),
        percentile(&gpu_submit_us, 0.50),
        percentile(&gpu_wait_us, 0.50),
        percentile(&total_us, 0.50),
        percentile(&total_us, 0.95),
        st.rects_drawn,
        st.glyphs_drawn,
    );
}

fn main() {
    println!("=== nd7-render Spike S2 Rust Benchmarks (release) ===");

    let t0 = Instant::now();
    let fonts = FontEngine::new(13.0, 2.0, None);
    let font_init_ms = t0.elapsed().as_secs_f64() * 1e3;
    let m = fonts.metrics();
    println!(
        "FontEngine::new (lazy mmap)        : {:6.2} ms (cell {}x{} px @ 2x, loaded {} faces)",
        font_init_ms,
        m.width_px,
        m.height_px,
        fonts.loaded_font_count()
    );

    let mut atlas = GlyphAtlas::new();
    let t1 = Instant::now();
    let gpu_ok = GpuRenderer::new_offscreen(1600, 1000, &mut atlas).is_ok();
    let gpu_init_ms = t1.elapsed().as_secs_f64() * 1e3;
    println!(
        "GpuRenderer::new_offscreen (Metal) : {:6.2} ms (available={})",
        gpu_init_ms, gpu_ok
    );

    // 1. Clean O(1) idle check
    let mut s80 = Surface::new_headless(
        SurfaceConfig {
            width_px: 1320,
            height_px: 800,
            scale_factor: 2.0,
            font_size_pt: 13.0,
            ..SurfaceConfig::default()
        },
        Box::new(NullHost),
    );
    s80.feed(b"$ echo hello\r\nhello\r\n$ ");
    let _ = s80.render(true);
    let clean_iters = 10_000usize;
    let tc = Instant::now();
    for _ in 0..clean_iters {
        assert!(!s80.render(false).unwrap());
    }
    let clean_ns = tc.elapsed().as_nanos() as f64 / clean_iters as f64;
    println!(
        "Clean-frame O(1) skip (render)     : {:6.1} ns/call",
        clean_ns
    );
    println!();

    // 2. Single-keystroke echo on 80x24
    let g80 = s80.cell_grid_size();
    println!(
        "Grid 1: {}x{} ({}x{} px/cell)",
        g80.cols, g80.rows, g80.cell_width_px, g80.cell_height_px
    );
    bench_frames("80x24 single-char keystroke", &mut s80, |s, i| {
        let ch = b'a' + (i % 26) as u8;
        s.feed(&[ch]);
    });

    // 3. Full 80x24 colored SGR screen
    let mut dense80 = Vec::new();
    for r in 0..g80.rows {
        dense80.extend_from_slice(format!("\x1b[{};1H", r + 1).as_bytes());
        for c in 0..g80.cols {
            let fg = 16 + ((usize::from(r) * 7 + usize::from(c) * 3) % 216);
            let bg = if c % 8 == 0 { 235 } else { 233 };
            let ch = (b'!' + ((usize::from(r) + usize::from(c)) % 90) as u8) as char;
            dense80.extend_from_slice(format!("\x1b[38;5;{fg};48;5;{bg}m{ch}").as_bytes());
        }
    }
    s80.feed(&dense80);
    bench_frames("80x24 full 256-color SGR", &mut s80, |s, i| {
        s.feed(format!("\x1b[1;1H{}", (b'A' + (i % 26) as u8) as char).as_bytes());
    });

    // 4. Emoji + CJK lazy fallback cold-to-warm
    let te = Instant::now();
    s80.feed("\x1b[2;1H🦀 🔥 🎉 🚀 日本語テスト  café naïve — bold/italic".as_bytes());
    let _ = s80.render(true);
    s80.wait_gpu_idle();
    let emoji_first_ms = te.elapsed().as_secs_f64() * 1e3;
    println!(
        "First emoji+CJK fallback frame     : {:6.2} ms (lazy mmap + rasterize)",
        emoji_first_ms
    );
    bench_frames("80x24 cached emoji + CJK + SGR", &mut s80, |s, i| {
        s.feed(format!("\x1b[1;1H{}", (b'a' + (i % 26) as u8) as char).as_bytes());
    });

    // 5. Large 200x60 dense truecolor grid
    let mut s200 = Surface::new_headless(
        SurfaceConfig {
            width_px: 3240,
            height_px: 2040,
            scale_factor: 2.0,
            font_size_pt: 13.0,
            ..SurfaceConfig::default()
        },
        Box::new(NullHost),
    );
    let g200 = s200.cell_grid_size();
    println!(
        "\nGrid 2: {}x{} ({}x{} px/cell)",
        g200.cols, g200.rows, g200.cell_width_px, g200.cell_height_px
    );
    let mut dense200 = Vec::new();
    for r in 0..g200.rows {
        dense200.extend_from_slice(format!("\x1b[{};1H", r + 1).as_bytes());
        for c in 0..g200.cols {
            let rv = (usize::from(c) * 2) % 255;
            let gv = (usize::from(r) * 4) % 255;
            let bv = ((usize::from(r) + usize::from(c)) * 3) % 255;
            let ch = (b'!' + ((usize::from(r) * 3 + usize::from(c)) % 90) as u8) as char;
            dense200.extend_from_slice(format!("\x1b[38;2;{rv};{gv};{bv}m{ch}").as_bytes());
        }
    }
    s200.feed(&dense200);
    bench_frames("200x60 dense truecolor (~12k cells)", &mut s200, |s, i| {
        s.feed(format!("\x1b[1;1H{}", (b'0' + (i % 10) as u8) as char).as_bytes());
    });
}
