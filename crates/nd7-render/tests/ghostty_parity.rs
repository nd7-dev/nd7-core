//! Exhaustive Ghostty rendering parity suite for `nd7-render` (excluding Arabic/RTL).
//!
//! Covers three verification tiers over headless Metal GPU readback:
//!
//! * **Tier 1 — Visual Property & Pixel Matrix:** SGR attributes, partial resets,
//!   colon/semicolon truecolor & 256-color, DECSCNM, OSC 4/10/11/12/104/110/111/112,
//!   BCE, DECSCUSR cursor shapes, focus hollow block, wide-head & wide-tail cursor,
//!   VS15/VS16 emoji vs. text presentation, keycaps/ZWJ/flags/combining marks,
//!   wide-char right-margin wrapping & half-overwrites, fallback-run breakout, blank
//!   Unicode spaces, Nerd Font icon containment, Box Drawing (128), Block Elements
//!   (32), Braille (256), Powerline Extra, Legacy Computing Sextants (60), DECSTBM /
//!   DECSLRM scroll margins, alt-screen restore, resize reflow, translucent explicit
//!   backgrounds, and 1×/2× DPI + zoom.
//! * **Tier 2 — Differential / Metamorphic GPU Oracles:** bit-identical GPU
//!   readback comparing (A) incremental live `Surface` vs. fresh cold `Surface`
//!   across a 50-step TUI mutation stream, (B) `build_fast_row` vs. `build_shaped_row`,
//!   and (C) shared `RenderContext` under sibling zoom + atlas growth vs. standalone.
//! * **Tier 3 — Real-World TUI Torture Captures:** Neovim splits + curly LSP
//!   diagnostics, `btop` Braille + block dashboard, `tmux` double borders + Powerline,
//!   `chafa` half-block/sextant truecolor art, and `starship` prompt.
//!
//! Run with `cargo test -p nd7-render --test ghostty_parity`.

use std::fmt::Write as _;

use nd7_render::context::RenderContext;
use nd7_render::surface::{NullHost, Surface, SurfaceConfig};
use nd7term::input::mouse::MousePosition;

const FONT_PT: f32 = 13.0;
const SCALE: f32 = 2.0;
const HIDE_CURSOR: &str = "\x1b[?25l";
const SHOW_CURSOR: &str = "\x1b[?25h";
const M2027: &str = "\x1b[?2027h";

const INK_DELTA: u8 = 24;
const CROP_DELTA: u8 = 8;
const CROP_DIFF_FRACTION: f64 = 0.005;

// ---------------------------------------------------------------------------
// Headless GPU render helpers
// ---------------------------------------------------------------------------

#[derive(Clone, Copy)]
struct Geom {
    cw: u32,
    ch: u32,
    pad_x: u32,
    pad_y: u32,
}

struct Shot {
    surface: Surface,
    geom: Geom,
    width: u32,
    height: u32,
    /// BGRA8 premultiplied readback buffer from Metal.
    px: Vec<u8>,
    /// Default background RGB sampled at `(0, 0)`.
    bg: [u8; 3],
}

impl Shot {
    fn new(geom: Geom, cols: u16, rows: u16, bytes: &str) -> Self {
        Self::with_opts(geom, cols, rows, bytes, true, 1.0, SCALE, FONT_PT, None)
    }

    #[allow(clippy::too_many_arguments)]
    fn with_opts(
        geom: Geom,
        cols: u16,
        rows: u16,
        bytes: &str,
        focused: bool,
        opacity: f32,
        scale_factor: f32,
        font_size_pt: f32,
        font_family: Option<String>,
    ) -> Self {
        let width_px = geom.pad_x * 2 + u32::from(cols) * geom.cw;
        let height_px = geom.pad_y * 2 + u32::from(rows) * geom.ch;
        let cfg = SurfaceConfig {
            width_px,
            height_px,
            scale_factor,
            font_size_pt,
            font_family,
            background_opacity: opacity,
            ..SurfaceConfig::default()
        };
        let mut surface = Surface::new_headless(cfg, Box::new(NullHost));
        surface.handle_focus(focused);
        surface.feed(bytes.as_bytes());
        surface.render(true).expect("offscreen render");
        surface.wait_gpu_idle();
        let (width, height, px) = surface.readback().expect("offscreen readback");
        let bg = [px[2], px[1], px[0]];
        Self {
            surface,
            geom,
            width,
            height,
            px,
            bg,
        }
    }

    fn rerender(&mut self, focused: bool) {
        self.surface.handle_focus(focused);
        self.surface.render(true).expect("offscreen render");
        self.surface.wait_gpu_idle();
        let (width, height, px) = self.surface.readback().expect("offscreen readback");
        self.width = width;
        self.height = height;
        self.bg = [px[2], px[1], px[0]];
        self.px = px;
    }

    fn feed_and_render(&mut self, bytes: &str, focused: bool) {
        self.surface.feed(bytes.as_bytes());
        self.rerender(focused);
    }

    /// Return `(r, g, b, a)` at physical pixel `(x, y)` (converts BGRA -> RGBA).
    #[inline]
    fn rgba(&self, x: u32, y: u32) -> [u8; 4] {
        let o = ((y * self.width + x) * 4) as usize;
        [self.px[o + 2], self.px[o + 1], self.px[o], self.px[o + 3]]
    }

    #[inline]
    fn cell_origin(&self, col: u32, row: u32) -> (u32, u32) {
        (
            self.geom.pad_x + col * self.geom.cw,
            self.geom.pad_y + row * self.geom.ch,
        )
    }

    #[inline]
    fn inked_against(&self, x: u32, y: u32, bg: [u8; 3]) -> bool {
        let p = self.rgba(x, y);
        p[0].abs_diff(bg[0]) > INK_DELTA
            || p[1].abs_diff(bg[1]) > INK_DELTA
            || p[2].abs_diff(bg[2]) > INK_DELTA
    }

    #[inline]
    fn inked(&self, x: u32, y: u32) -> bool {
        self.inked_against(x, y, self.bg)
    }

    fn crop(&self, col: u32, row: u32, span: u32) -> Vec<u8> {
        let (x0, y0) = self.cell_origin(col, row);
        let bytes = (span * self.geom.cw * 4) as usize;
        let mut out = Vec::with_capacity(bytes * self.geom.ch as usize);
        for y in y0..y0 + self.geom.ch {
            let o = ((y * self.width + x0) * 4) as usize;
            out.extend_from_slice(&self.px[o..o + bytes]);
        }
        out
    }

    fn cell_ink(&self, col: u32, row: u32) -> u32 {
        self.cell_ink_against(col, row, self.bg)
    }

    fn cell_ink_against(&self, col: u32, row: u32, bg: [u8; 3]) -> u32 {
        let (x0, y0) = self.cell_origin(col, row);
        let mut n = 0;
        for y in y0..y0 + self.geom.ch {
            for x in x0..x0 + self.geom.cw {
                n += u32::from(self.inked_against(x, y, bg));
            }
        }
        n
    }

    /// Inked pixel count in sub-rect `[x0, x1) x [y0, y1)` local to cell `(col, row)`.
    fn ink_in(&self, col: u32, row: u32, x0: u32, y0: u32, x1: u32, y1: u32) -> u32 {
        let (ox, oy) = self.cell_origin(col, row);
        (y0..y1)
            .map(|y| (x0..x1).filter(|&x| self.inked(ox + x, oy + y)).count() as u32)
            .sum()
    }

    /// Average luminance `(R + G + B) / 3` across inked pixels of cell `(col, row)`.
    fn mean_ink_rgb(&self, col: u32, row: u32, bg: [u8; 3]) -> Option<[f64; 3]> {
        let (x0, y0) = self.cell_origin(col, row);
        let (mut sr, mut sg, mut sb, mut n) = (0.0, 0.0, 0.0, 0u64);
        for y in y0..y0 + self.geom.ch {
            for x in x0..x0 + self.geom.cw {
                if self.inked_against(x, y, bg) {
                    let p = self.rgba(x, y);
                    sr += f64::from(p[0]);
                    sg += f64::from(p[1]);
                    sb += f64::from(p[2]);
                    n += 1;
                }
            }
        }
        (n > 0).then_some([sr / n as f64, sg / n as f64, sb / n as f64])
    }

    /// Peak pixel (by distance from `bg`) inside cell `(col, row)`.
    fn peak_ink_rgb(&self, col: u32, row: u32, bg: [u8; 3]) -> Option<[u8; 3]> {
        let (x0, y0) = self.cell_origin(col, row);
        let mut best_dist = 0u32;
        let mut best = None;
        for y in y0..y0 + self.geom.ch {
            for x in x0..x0 + self.geom.cw {
                let p = self.rgba(x, y);
                let d = u32::from(p[0].abs_diff(bg[0]))
                    + u32::from(p[1].abs_diff(bg[1]))
                    + u32::from(p[2].abs_diff(bg[2]));
                if d > best_dist {
                    best_dist = d;
                    best = Some([p[0], p[1], p[2]]);
                }
            }
        }
        (best_dist > u32::from(INK_DELTA)).then_some(best?)
    }
}

fn probe_geometry() -> Option<Geom> {
    let mut surface = Surface::new_headless(
        SurfaceConfig {
            width_px: 400,
            height_px: 200,
            scale_factor: SCALE,
            font_size_pt: FONT_PT,
            ..SurfaceConfig::default()
        },
        Box::new(NullHost),
    );
    surface.render(true).ok()?;
    surface.readback()?;
    let g = surface.cell_grid_size();
    let (pad_x, pad_y) = surface.padding_px();
    Some(Geom {
        cw: g.cell_width_px,
        ch: g.cell_height_px,
        pad_x: pad_x as u32,
        pad_y: pad_y as u32,
    })
}

fn differing_pixels(a: &[u8], b: &[u8], delta: u8) -> usize {
    a.as_chunks::<4>()
        .0
        .iter()
        .zip(b.as_chunks::<4>().0)
        .filter(|(p, q)| (0..4).any(|i| p[i].abs_diff(q[i]) > delta))
        .count()
}

fn same_crop(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let pixels = a.len() / 4;
    (differing_pixels(a, b, CROP_DELTA) as f64) <= CROP_DIFF_FRACTION * pixels as f64
}

fn assert_rgb_close(
    actual: [u8; 3],
    expected: [u8; 3],
    tol: u8,
    label: &str,
) -> Result<(), String> {
    if actual[0].abs_diff(expected[0]) <= tol
        && actual[1].abs_diff(expected[1]) <= tol
        && actual[2].abs_diff(expected[2]) <= tol
    {
        Ok(())
    } else {
        Err(format!(
            "{label}: got RGB({},{},{}), expected RGB({},{},{}) ±{tol}",
            actual[0], actual[1], actual[2], expected[0], expected[1], expected[2]
        ))
    }
}

fn mirror_crop_h(crop: &[u8], cw: u32) -> Vec<u8> {
    let row = (cw * 4) as usize;
    let mut out = Vec::with_capacity(crop.len());
    for line in crop.chunks_exact(row) {
        out.extend(line.as_chunks::<4>().0.iter().rev().flatten());
    }
    out
}

fn mirror_crop_v(crop: &[u8], cw: u32) -> Vec<u8> {
    let row = (cw * 4) as usize;
    let mut out = Vec::with_capacity(crop.len());
    for line in crop.chunks_exact(row).rev() {
        out.extend_from_slice(line);
    }
    out
}

// ---------------------------------------------------------------------------
// Tier 1: SGR, Colors, Dynamic Palette, BCE
// ---------------------------------------------------------------------------

fn test_sgr_bold_italic_matrix(geom: Geom) -> Result<(), String> {
    let shot = Shot::new(
        geom,
        16,
        1,
        &format!("{HIDE_CURSOR}H \x1b[1mH\x1b[0m \x1b[3mH\x1b[0m \x1b[1;3mH\x1b[0m"),
    );
    let reg = shot.crop(0, 0, 1);
    let bold = shot.crop(2, 0, 1);
    let ital = shot.crop(4, 0, 1);
    let bi = shot.crop(6, 0, 1);

    if same_crop(&reg, &bold) {
        return Err("SGR 1 (bold) renders identically to regular".into());
    }
    if same_crop(&reg, &ital) {
        return Err("SGR 3 (italic) renders identically to regular".into());
    }
    if same_crop(&bi, &bold) || same_crop(&bi, &ital) || same_crop(&bi, &reg) {
        return Err("SGR 1;3 (bold+italic) does not differ from bold, italic, and regular".into());
    }
    Ok(())
}

fn test_sgr_faint_and_inverse(geom: Geom) -> Result<(), String> {
    let shot = Shot::new(
        geom,
        16,
        1,
        &format!(
            "{HIDE_CURSOR}M \x1b[2mM\x1b[0m \x1b[7mM\x1b[0m \x1b[2;7mM\x1b[0m \x1b[38;2;240;40;40;48;2;20;60;220;7m \x1b[0m"
        ),
    );
    let reg_peak = shot
        .peak_ink_rgb(0, 0, shot.bg)
        .ok_or("regular M drew no ink")?;
    let faint_peak = shot
        .peak_ink_rgb(2, 0, shot.bg)
        .ok_or("faint M drew no ink")?;
    let luma = |c: [u8; 3]| u32::from(c[0]) + u32::from(c[1]) + u32::from(c[2]);
    if !(luma(shot.bg) < luma(faint_peak) && luma(faint_peak) < luma(reg_peak)) {
        return Err(format!(
            "faint luminance {:?} not strictly between bg {:?} and fg {:?}",
            faint_peak, shot.bg, reg_peak
        ));
    }

    // Inverse cell (col 4): corner pixel should match default fg (bright), glyph should be dark.
    let (ix, iy) = shot.cell_origin(4, 0);
    let inv_corner = shot.rgba(ix, iy);
    if luma([inv_corner[0], inv_corner[1], inv_corner[2]]) <= luma(shot.bg) + 100 {
        return Err(format!(
            "inverse cell background {:?} did not swap to bright default fg",
            inv_corner
        ));
    }

    // Faint + inverse (col 6) must differ from plain inverse (col 4).
    if same_crop(&shot.crop(4, 0, 1), &shot.crop(6, 0, 1)) {
        return Err("SGR 2;7 (faint+inverse) looks identical to SGR 7 (inverse)".into());
    }

    // Explicit fg(240,40,40) + bg(20,60,220) + inverse on space (col 8) => cell bg must be (240,40,40).
    let (sx, sy) = shot.cell_origin(8, 0);
    let swapped = shot.rgba(sx + geom.cw / 2, sy + geom.ch / 2);
    assert_rgb_close(
        [swapped[0], swapped[1], swapped[2]],
        [240, 40, 40],
        3,
        "inverse explicit fg->bg",
    )?;
    Ok(())
}

fn test_sgr_invisible_hides_glyph_preserves_bg(geom: Geom) -> Result<(), String> {
    let shot = Shot::new(
        geom,
        12,
        1,
        &format!(
            "{HIDE_CURSOR}\x1b[48;2;30;120;200;38;2;255;255;0;8mH\x1b[0m \x1b[48;2;30;120;200m \x1b[0m"
        ),
    );
    if !same_crop(&shot.crop(0, 0, 1), &shot.crop(2, 0, 1)) {
        return Err("SGR 8 (invisible) still drew glyph ink over cell background".into());
    }
    let (x, y) = shot.cell_origin(0, 0);
    let c = shot.rgba(x + geom.cw / 2, y + geom.ch / 2);
    assert_rgb_close([c[0], c[1], c[2]], [30, 120, 200], 3, "SGR 8 cell bg")?;
    Ok(())
}

fn test_sgr_invisible_suppresses_decorations(geom: Geom) -> Result<(), String> {
    let shot = Shot::new(
        geom,
        12,
        1,
        &format!("{HIDE_CURSOR}\x1b[4;9;53;8;48;2;40;80;140mH\x1b[0m \x1b[48;2;40;80;140m \x1b[0m"),
    );
    if !same_crop(&shot.crop(0, 0, 1), &shot.crop(2, 0, 1)) {
        return Err(
            "SGR 8 (invisible) leaked underline, strikethrough, or overline decorations".into(),
        );
    }
    // Also verify on shaped row (with non-ASCII neighbor forcing build_shaped_row).
    let shaped = Shot::new(
        geom,
        12,
        1,
        &format!(
            "{HIDE_CURSOR}\x1b[4;9;53;8;48;2;40;80;140mH\x1b[0m \x1b[48;2;40;80;140m \x1b[0m\u{00E9}"
        ),
    );
    if !same_crop(&shaped.crop(0, 0, 1), &shaped.crop(2, 0, 1)) {
        return Err("SGR 8 (invisible) leaked decorations on build_shaped_row path".into());
    }
    Ok(())
}

fn test_sgr_underlines_and_decorations(geom: Geom) -> Result<(), String> {
    // Spaces with each underline style so we isolate pure decoration pixels.
    let shot = Shot::new(
        geom,
        24,
        2,
        &format!(
            "{HIDE_CURSOR}\
             \x1b[4:1m  \x1b[0m \
             \x1b[4:2m  \x1b[0m \
             \x1b[4:3m  \x1b[0m \
             \x1b[4:4m  \x1b[0m \
             \x1b[4:5m  \x1b[0m \
             \x1b[21m  \x1b[0m\r\n\
             \x1b[4;58;2;255;20;20m  \x1b[0m \
             \x1b[4;58;5;46m  \x1b[0m \
             \x1b[4;58;2;255;20;20;59m  \x1b[0m \
             \x1b[9m  \x1b[0m \
             \x1b[53m  \x1b[0m"
        ),
    );

    let styles = [
        ("single(4:1)", shot.crop(0, 0, 2)),
        ("double(4:2)", shot.crop(3, 0, 2)),
        ("curly(4:3)", shot.crop(6, 0, 2)),
        ("dotted(4:4)", shot.crop(9, 0, 2)),
        ("dashed(4:5)", shot.crop(12, 0, 2)),
    ];
    for (name, _) in &styles {
        let col = match *name {
            "single(4:1)" => 0,
            "double(4:2)" => 3,
            "curly(4:3)" => 6,
            "dotted(4:4)" => 9,
            _ => 12,
        };
        if shot.cell_ink(col, 0) == 0 {
            return Err(format!("{name} drew zero pixels"));
        }
    }
    for i in 0..styles.len() {
        for j in (i + 1)..styles.len() {
            if same_crop(&styles[i].1, &styles[j].1) {
                return Err(format!(
                    "{} and {} rendered identically",
                    styles[i].0, styles[j].0
                ));
            }
        }
    }
    // SGR 21 must equal SGR 4:2 (double underline).
    if !same_crop(&shot.crop(3, 0, 2), &shot.crop(15, 0, 2)) {
        return Err("SGR 21 did not match SGR 4:2 double underline".into());
    }

    // Row 1 col 0: red RGB underline (58;2;255;20;20).
    let red_ul = shot
        .peak_ink_rgb(0, 1, shot.bg)
        .ok_or("58;2 red underline drew nothing")?;
    assert_rgb_close(red_ul, [255, 20, 20], 8, "SGR 58;2 red underline")?;

    // Row 1 col 3: palette 46 (#00ff00) underline.
    let green_ul = shot
        .peak_ink_rgb(3, 1, shot.bg)
        .ok_or("58;5 palette underline drew nothing")?;
    if !(green_ul[1] > 200 && green_ul[0] < 40 && green_ul[2] < 40) {
        return Err(format!(
            "SGR 58;5;46 expected bright green, got {:?}",
            green_ul
        ));
    }

    // Row 1 col 6: SGR 59 resets underline color back to default fg (matches row 0 col 0).
    if !same_crop(&shot.crop(6, 1, 2), &shot.crop(0, 0, 2)) {
        return Err("SGR 59 did not reset underline color to foreground".into());
    }

    // Row 1 col 9: strikethrough (SGR 9) must ink middle band, not top or bottom.
    let mid_ink = shot.ink_in(9, 1, 0, geom.ch / 4, geom.cw, (geom.ch * 3) / 4);
    let top_ink = shot.ink_in(9, 1, 0, 0, geom.cw, geom.ch / 4);
    if mid_ink == 0 || top_ink != 0 {
        return Err(format!(
            "SGR 9 strikethrough ink misplaced: mid={mid_ink}, top={top_ink}"
        ));
    }

    // Row 1 col 12: overline (SGR 53) must ink top band, not bottom half.
    let over_top = shot.ink_in(12, 1, 0, 0, geom.cw, geom.ch / 4);
    let over_bot = shot.ink_in(12, 1, 0, geom.ch / 2, geom.cw, geom.ch);
    if over_top == 0 || over_bot != 0 {
        return Err(format!(
            "SGR 53 overline ink misplaced: top={over_top}, bot={over_bot}"
        ));
    }
    Ok(())
}

fn test_curly_underline_smooth_wave(geom: Geom) -> Result<(), String> {
    let shot = Shot::new(geom, 6, 1, &format!("{HIDE_CURSOR}\x1b[4:3m    \x1b[0m"));
    let (x0, y0) = shot.cell_origin(0, 0);
    let span = 4 * geom.cw;
    // Compute vertical ink centroid y(x) for every pixel column across 4 cells.
    let mut centroids = Vec::with_capacity(span as usize);
    for dx in 0..span {
        let mut sy = 0.0f64;
        let mut sw = 0.0f64;
        for dy in 0..geom.ch {
            let p = shot.rgba(x0 + dx, y0 + dy);
            let w = f64::from(p[0].abs_diff(shot.bg[0]))
                + f64::from(p[1].abs_diff(shot.bg[1]))
                + f64::from(p[2].abs_diff(shot.bg[2]));
            if w > 12.0 {
                sy += f64::from(dy) * w;
                sw += w;
            }
        }
        if sw <= 0.0 {
            return Err(format!("curly underline has a horizontal gap at dx={dx}"));
        }
        centroids.push(sy / sw);
    }
    // A smooth sine wave has >= 3 distinct centroid y-levels per cell and no abrupt
    // discontinuous jump > 1.8 px between adjacent pixel columns (whereas 4 stepped
    // rects only ever occupy 2 flat y-levels with vertical cliff jumps).
    let mut distinct_levels: Vec<i32> = centroids
        .iter()
        .take(geom.cw as usize)
        .map(|y| (y * 2.0).round() as i32)
        .collect();
    distinct_levels.sort_unstable();
    distinct_levels.dedup();
    let max_step = centroids
        .windows(2)
        .map(|w| (w[1] - w[0]).abs())
        .fold(0.0f64, f64::max);
    if distinct_levels.len() < 3 || max_step > 1.8 {
        return Err(format!(
            "curly underline is stepped rather than smooth: distinct half-px y levels={}, max adjacent step={max_step:.2}px",
            distinct_levels.len()
        ));
    }
    Ok(())
}

fn test_sgr_partial_resets(geom: Geom) -> Result<(), String> {
    // Turn everything on, then reset one attribute at a time and compare with direct styling.
    let shot = Shot::new(
        geom,
        20,
        2,
        &format!(
            "{HIDE_CURSOR}\
             \x1b[1;3;4;9;53;7;38;2;255;100;0;48;2;10;40;80;58;2;0;255;0m\
             \x1b[22;23;24;27;28;29;39;49;55;59mA\x1b[0m \
             A\r\n\
             \x1b[1;3;4;22mB\x1b[0m \x1b[3;4mB\x1b[0m \
             \x1b[1;3;4;23mB\x1b[0m \x1b[1;4mB\x1b[0m \
             \x1b[1;3;4;24mB\x1b[0m \x1b[1;3mB\x1b[0m"
        ),
    );
    if !same_crop(&shot.crop(0, 0, 1), &shot.crop(2, 0, 1)) {
        return Err("full set of partial SGR resets did not restore plain styling".into());
    }
    for (col_a, col_b, label) in [
        (0, 2, "SGR 22 (reset bold/faint)"),
        (4, 6, "SGR 23 (reset italic)"),
        (8, 10, "SGR 24 (reset underline)"),
    ] {
        if !same_crop(&shot.crop(col_a, 1, 1), &shot.crop(col_b, 1, 1)) {
            return Err(format!("{label} disturbed sibling attributes"));
        }
    }
    Ok(())
}

fn test_colors_colon_and_truecolor(geom: Geom) -> Result<(), String> {
    let shot = Shot::new(
        geom,
        24,
        2,
        &format!(
            "{HIDE_CURSOR}\
             \x1b[48;2;123;45;210m \x1b[0m \
             \x1b[48:2::123:45:210m \x1b[0m \
             \x1b[48:2:123:45:210m \x1b[0m \
             \x1b[48;5;196m \x1b[0m \
             \x1b[48:5:196m \x1b[0m\r\n\
             \x1b[38;2;200;80;30mM\x1b[0m \
             \x1b[38:2::200:80:30mM\x1b[0m"
        ),
    );
    let (x, y) = shot.cell_origin(0, 0);
    let rgb = shot.rgba(x + geom.cw / 2, y + geom.ch / 2);
    assert_rgb_close(
        [rgb[0], rgb[1], rgb[2]],
        [123, 45, 210],
        3,
        "48;2 truecolor",
    )?;
    if !same_crop(&shot.crop(0, 0, 1), &shot.crop(2, 0, 1)) {
        return Err("48:2::r:g:b colon syntax did not match 48;2;r;g;b".into());
    }
    if !same_crop(&shot.crop(0, 0, 1), &shot.crop(4, 0, 1)) {
        return Err("48:2:r:g:b colon syntax did not match 48;2;r;g;b".into());
    }
    if !same_crop(&shot.crop(6, 0, 1), &shot.crop(8, 0, 1)) {
        return Err("48:5:196 colon syntax did not match 48;5;196".into());
    }
    if !same_crop(&shot.crop(0, 1, 1), &shot.crop(2, 1, 1)) {
        return Err("38:2::r:g:b colon fg syntax did not match 38;2;r;g;b".into());
    }
    Ok(())
}

fn test_dynamic_colors_osc_and_decscnm(geom: Geom) -> Result<(), String> {
    let mut shot = Shot::new(
        geom,
        16,
        2,
        &format!("{HIDE_CURSOR}Plain\r\n\x1b[41m  \x1b[0m"),
    );
    let orig_bg = shot.bg;
    let orig_px = shot.px.clone();

    // 1. DECSCNM (?5h) swaps default bg & fg; ?5l restores byte-for-byte.
    shot.feed_and_render("\x1b[?5h", true);
    if shot.bg == orig_bg {
        return Err("DECSCNM (?5h) did not swap default background color".into());
    }
    shot.feed_and_render("\x1b[?5l", true);
    if differing_pixels(&shot.px, &orig_px, 0) != 0 {
        return Err("DECSCNM (?5l) did not restore exact original pixels".into());
    }

    // 2. OSC 4 mutates palette entry 1 live on already-drawn cell; OSC 104 restores it.
    let (px, py) = shot.cell_origin(0, 1);
    let before_p1 = shot.rgba(px + geom.cw / 2, py + geom.ch / 2);
    shot.feed_and_render("\x1b]4;1;rgb:00/ff/88\x07", true);
    let after_p1 = shot.rgba(px + geom.cw / 2, py + geom.ch / 2);
    assert_rgb_close(
        [after_p1[0], after_p1[1], after_p1[2]],
        [0, 255, 136],
        3,
        "OSC 4;1 live palette update",
    )?;
    shot.feed_and_render("\x1b]104;1\x07", true);
    let reset_p1 = shot.rgba(px + geom.cw / 2, py + geom.ch / 2);
    assert_rgb_close(
        [reset_p1[0], reset_p1[1], reset_p1[2]],
        [before_p1[0], before_p1[1], before_p1[2]],
        1,
        "OSC 104;1 restore",
    )?;

    // 3. OSC 11 (bg), OSC 10 (fg), OSC 12 (cursor) + OSC 110/111/112 reset.
    shot.feed_and_render("\x1b]11;rgb:10/40/20\x07\x1b]10;rgb:ff/ee/11\x07", true);
    assert_rgb_close(shot.bg, [0x10, 0x40, 0x20], 3, "OSC 11 bg override")?;
    let fg_peak = shot
        .peak_ink_rgb(0, 0, shot.bg)
        .ok_or("Plain text vanished after OSC 10/11")?;
    assert_rgb_close(fg_peak, [0xFF, 0xEE, 0x11], 8, "OSC 10 fg override")?;

    shot.feed_and_render("\x1b]111\x07\x1b]110\x07", true);
    assert_rgb_close(shot.bg, orig_bg, 1, "OSC 111 bg reset")?;

    // OSC 12 cursor color check.
    shot.feed_and_render(
        &format!("{SHOW_CURSOR}\x1b[1;10H\x1b[2 q\x1b]12;rgb:ff/00/cc\x07"),
        true,
    );
    let (cx, cy) = shot.cell_origin(9, 0);
    let cur = shot.rgba(cx + geom.cw / 2, cy + geom.ch / 2);
    assert_rgb_close([cur[0], cur[1], cur[2]], [255, 0, 204], 3, "OSC 12 cursor")?;
    Ok(())
}

fn test_bce_background_color_erase(geom: Geom) -> Result<(), String> {
    // Active BCE background (20, 90, 160) across ED, EL, ECH, IL, DL, SU, SD.
    let bce = [20u8, 90, 160];
    let shot = Shot::new(
        geom,
        12,
        5,
        &format!(
            "{HIDE_CURSOR}\
             Row0Row0Row0\r\n\
             Row1Row1Row1\r\n\
             Row2Row2Row2\r\n\
             Row3Row3Row3\r\n\
             Row4Row4Row4\
             \x1b[48;2;20;90;160m\
             \x1b[1;5H\x1b[K\
             \x1b[2;3H\x1b[4X\
             \x1b[4;1H\x1b[1L\
             \x1b[1S"
        ),
    );
    // After SU 1: old row 0 scrolled off; old row 1 (with ECH at cols 2..6) is now row 0;
    // old row 3 (inserted blank BCE line from IL) is now row 2; new bottom row 4 is BCE.
    for (col, row, label) in [(3, 0, "BCE ECH"), (1, 2, "BCE IL"), (6, 4, "BCE SU")] {
        let (x, y) = shot.cell_origin(col, row);
        let p = shot.rgba(x + geom.cw / 2, y + geom.ch / 2);
        assert_rgb_close([p[0], p[1], p[2]], bce, 3, label)?;
    }

    // Separate ED 2 check.
    let ed = Shot::new(
        geom,
        8,
        3,
        &format!("{HIDE_CURSOR}ABCDEFGH\x1b[48;2;20;90;160m\x1b[2J"),
    );
    let (x, y) = ed.cell_origin(4, 1);
    let p = ed.rgba(x + geom.cw / 2, y + geom.ch / 2);
    assert_rgb_close([p[0], p[1], p[2]], bce, 3, "BCE ED 2")?;
    Ok(())
}

// ---------------------------------------------------------------------------
// Tier 1: Cursor & Focus Geometry
// ---------------------------------------------------------------------------

fn test_cursor_shapes_focus_and_visibility(geom: Geom) -> Result<(), String> {
    let mut shot = Shot::new(geom, 10, 2, "\x1b[2 q\x1b[1;3H");
    let area = geom.cw * geom.ch;

    // Block cursor (DECSCUSR 2): fills 100% of cell (2, 0).
    let block_ink = shot.cell_ink(2, 0);
    if block_ink != area {
        return Err(format!("block cursor filled {block_ink} of {area} px"));
    }

    // Unfocused block cursor -> hollow outline (perimeter inked, interior blank).
    shot.rerender(false);
    let hollow_interior = shot.ink_in(2, 0, 4, 4, geom.cw - 4, geom.ch - 4);
    let hollow_total = shot.cell_ink(2, 0);
    if hollow_total == 0 || hollow_interior != 0 {
        return Err(format!(
            "unfocused hollow cursor malformed: total={hollow_total}, interior={hollow_interior}"
        ));
    }

    // Underline cursor (DECSCUSR 4): bottom strip inked, top 70% blank.
    shot.feed_and_render("\x1b[4 q", true);
    let ul_top = shot.ink_in(2, 0, 0, 0, geom.cw, (geom.ch * 7) / 10);
    let ul_bot = shot.ink_in(2, 0, 0, (geom.ch * 7) / 10, geom.cw, geom.ch);
    if ul_top != 0 || ul_bot == 0 {
        return Err(format!(
            "underline cursor misplaced: top={ul_top}, bot={ul_bot}"
        ));
    }

    // Bar cursor (DECSCUSR 6): left strip inked, right 60% blank.
    shot.feed_and_render("\x1b[6 q", true);
    let bar_left = shot.ink_in(2, 0, 0, 0, geom.cw / 2, geom.ch);
    let bar_right = shot.ink_in(2, 0, geom.cw / 2, 0, geom.cw, geom.ch);
    if bar_left == 0 || bar_right != 0 {
        return Err(format!(
            "bar cursor misplaced: left={bar_left}, right={bar_right}"
        ));
    }

    // DECTCEM (?25l) hides cursor completely.
    shot.feed_and_render(HIDE_CURSOR, true);
    if shot.cell_ink(2, 0) != 0 {
        return Err("DECTCEM (?25l) left cursor pixels visible".into());
    }
    Ok(())
}

fn test_cursor_on_wide_head_and_scrolloff(geom: Geom) -> Result<(), String> {
    // Cursor parked on wide head (col 0) of '日' must paint cursor across both cols 0 and 1.
    let mut shot = Shot::new(
        geom,
        8,
        2,
        &format!("{SHOW_CURSOR}\x1b[2 q\u{65E5}A\x1b[1;1H"),
    );
    let (c0, c1) = (shot.cell_ink(0, 0), shot.cell_ink(1, 0));
    let area = geom.cw * geom.ch;
    // Block cursor fills the background of both columns (minus dark inverted glyph strokes).
    if c0 * 2 < area || c1 * 2 < area {
        return Err(format!(
            "wide-head block cursor did not span both cells: col0={c0}/{area}, col1={c1}/{area}"
        ));
    }
    // Cell 2 ('A') should NOT have cursor background filling its corner.
    let (ax, ay) = shot.cell_origin(2, 0);
    if shot.inked(ax, ay) {
        return Err("wide-head block cursor spilled into cell 2".into());
    }

    // Push cursor off viewport by scrolling up into scrollback.
    shot.feed_and_render("\r\nL1\r\nL2\r\nL3\r\nL4\r\n", true);
    shot.surface
        .handle_scroll(-10, 0, MousePosition { x: 0.0, y: 0.0 });
    shot.rerender(true);
    let (cx, cy) = shot.cell_origin(0, 0);
    let top_left = shot.rgba(cx, cy);
    assert_rgb_close(
        [top_left[0], top_left[1], top_left[2]],
        shot.bg,
        2,
        "cursor scrolled off",
    )?;
    Ok(())
}

fn test_cursor_on_wide_tail_spans_two_cells(geom: Geom) -> Result<(), String> {
    // Park cursor explicitly on col 2 (1-based) = logical col 1 = SpacerTail of '日'.
    let head = Shot::new(
        geom,
        8,
        1,
        &format!("{SHOW_CURSOR}\x1b[2 q\u{65E5}A\x1b[1;1H"),
    );
    let tail = Shot::new(
        geom,
        8,
        1,
        &format!("{SHOW_CURSOR}\x1b[2 q\u{65E5}A\x1b[1;2H"),
    );
    if !same_crop(&head.crop(0, 0, 2), &tail.crop(0, 0, 2)) {
        return Err(
            "cursor on wide SpacerTail (col 1) did not highlight the full 2-cell wide glyph like wide head (col 0)"
                .into(),
        );
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Tier 1: Unicode, VS15/VS16, Emoji, Wide Boundaries, Multilingual
// ---------------------------------------------------------------------------

fn test_bare_text_symbols_monochrome_tinted(geom: Geom) -> Result<(), String> {
    // Text-default Dingbats/Misc Symbols in U+2600..=U+27BF MUST render monochrome and adopt fg color.
    let shot = Shot::new(
        geom,
        20,
        1,
        &format!(
            "{HIDE_CURSOR}\x1b[38;2;0;240;40m\u{2713} \u{2717} \u{2605} \u{2665} \u{26A0} \u{2702}\x1b[0m"
        ),
    );
    for (col, name) in [
        (0, "U+2713 check"),
        (2, "U+2717 ballot-x"),
        (4, "U+2605 star"),
        (6, "U+2665 heart"),
        (8, "U+26A0 warning"),
        (10, "U+2702 scissors"),
    ] {
        let peak = shot
            .peak_ink_rgb(col, 0, shot.bg)
            .ok_or_else(|| format!("{name} drew no ink"))?;
        // Monochrome green tint: G must dominate both R and B strongly.
        if !(peak[1] > 160 && peak[0] < 60 && peak[2] < 80) {
            return Err(format!(
                "{name} did not tint to monochrome green fg (got RGB({},{},{}) — likely routed to color emoji)",
                peak[0], peak[1], peak[2]
            ));
        }
    }
    Ok(())
}

fn test_vs15_forces_monochrome_and_vs16_forces_color_emoji(geom: Geom) -> Result<(), String> {
    // VS15 (U+FE0E) forces monochrome tinted text; VS16 (U+FE0F) forces 2-cell color emoji.
    let shot = Shot::new(
        geom,
        24,
        2,
        &format!(
            "{HIDE_CURSOR}{M2027}\
             \x1b[38;2;0;240;40m\u{2665}\u{FE0E} \u{26A0}\u{FE0E} \u{2600}\u{FE0E}\x1b[0m\r\n\
             \x1b[38;2;0;240;40m\u{2665}\u{FE0F} \u{26A0}\u{FE0F}\x1b[0m"
        ),
    );
    // Row 0: VS15 monochrome green hearts/warning/sun.
    for (col, name) in [(0, "heart+VS15"), (2, "warning+VS15"), (4, "sun+VS15")] {
        let peak = shot
            .peak_ink_rgb(col, 0, shot.bg)
            .ok_or_else(|| format!("{name} drew no ink"))?;
        if !(peak[1] > 150 && peak[0] < 60 && peak[2] < 80) {
            return Err(format!(
                "{name} did not render monochrome green (got RGB({},{},{}))",
                peak[0], peak[1], peak[2]
            ));
        }
    }
    // Row 1: VS16 color red heart (cols 0..2) and yellow warning (cols 3..5) MUST ignore green tint.
    let heart_mean = shot
        .mean_ink_rgb(0, 1, shot.bg)
        .ok_or("heart+VS16 drew no ink")?;
    if heart_mean[0] <= heart_mean[1] + 20.0 {
        return Err(format!(
            "heart+VS16 expected red color emoji, got mean RGB({:.0},{:.0},{:.0})",
            heart_mean[0], heart_mean[1], heart_mean[2]
        ));
    }
    let warn_mean = shot
        .mean_ink_rgb(3, 1, shot.bg)
        .ok_or("warning+VS16 drew no ink")?;
    if warn_mean[0] < 120.0 {
        return Err(format!(
            "warning+VS16 expected yellow/amber color emoji, got mean RGB({:.0},{:.0},{:.0})",
            warn_mean[0], warn_mean[1], warn_mean[2]
        ));
    }
    Ok(())
}

fn test_keycap_zwj_flags_and_combining(geom: Geom) -> Result<(), String> {
    let shot = Shot::new(
        geom,
        24,
        2,
        &format!(
            "{HIDE_CURSOR}{M2027}\
             1\u{FE0F}\u{20E3} \u{1F44D}\u{1F3FD} \u{1F469}\u{1F3FD}\u{200D}\u{1F4BB} \u{1F3F3}\u{FE0F}\u{200D}\u{1F308} \u{1F1EF}\u{1F1F5}\r\n\
             e\u{0301}\u{0308}\u{0323}|"
        ),
    );
    // Keycap '1️⃣' at cols 0..2 must differ from plain ASCII '1'.
    let plain_one = Shot::new(geom, 8, 1, &format!("{HIDE_CURSOR}1"));
    if same_crop(&shot.crop(0, 0, 2), &plain_one.crop(0, 0, 2)) {
        return Err("keycap 1️⃣ rendered identically to plain ASCII '1'".into());
    }
    // Every emoji sequence must draw ink inside its 2-cell slot.
    for (col, name) in [
        (0, "keycap 1️⃣"),
        (3, "skin-tone 👍🏽"),
        (6, "ZWJ 👩🏽‍💻"),
        (9, "ZWJ flag 🏳️‍🌈"),
        (12, "flag 🇯🇵"),
    ] {
        if shot.cell_ink(col, 0) + shot.cell_ink(col + 1, 0) == 0 {
            return Err(format!("{name} drew zero ink"));
        }
    }
    // Stacked combining marks `ẹ́̈|` must occupy cell 0 only, with `|` intact at cell 1.
    let bar_ref = Shot::new(geom, 8, 1, &format!("{HIDE_CURSOR} |"));
    if shot.cell_ink(0, 1) == 0 {
        return Err("stacked combining marks drew no ink".into());
    }
    if !same_crop(&shot.crop(1, 1, 1), &bar_ref.crop(1, 0, 1)) {
        return Err("stacked combining marks shifted or corrupted cell 1 `|`".into());
    }
    Ok(())
}

fn test_wide_char_margin_wrap_and_overwrite(geom: Geom) -> Result<(), String> {
    // 5-col grid: 4 ASCII chars + wide '日' at col 4 must wrap '日' onto row 1 cols 0..2,
    // leaving col 4 of row 0 as clean blank SpacerHead.
    let wrap = Shot::new(geom, 5, 2, &format!("{HIDE_CURSOR}ABCD\u{65E5}"));
    if wrap.cell_ink(4, 0) != 0 {
        return Err("wide char at rightmost col left clipped ink in SpacerHead cell".into());
    }
    if wrap.cell_ink(0, 1) + wrap.cell_ink(1, 1) == 0 {
        return Err("wide char wrapped from right margin drew no ink on row 1".into());
    }

    // Overwriting left half (col 0) of '日' with 'X' must erase col 1 completely.
    let ov_left = Shot::new(geom, 6, 1, &format!("{HIDE_CURSOR}\u{65E5}Z\x1b[1;1HX"));
    let ref_left = Shot::new(geom, 6, 1, &format!("{HIDE_CURSOR}X Z"));
    if !same_crop(&ov_left.crop(0, 0, 3), &ref_left.crop(0, 0, 3)) {
        return Err("overwriting left half of wide char left orphaned ink".into());
    }

    // Overwriting right half (col 1) of '日' with 'X' must erase col 0 completely.
    let ov_right = Shot::new(geom, 6, 1, &format!("{HIDE_CURSOR}\u{65E5}Z\x1b[1;2HX"));
    let ref_right = Shot::new(geom, 6, 1, &format!("{HIDE_CURSOR} XZ"));
    if !same_crop(&ov_right.crop(0, 0, 3), &ref_right.crop(0, 0, 3)) {
        return Err("overwriting right half of wide char left orphaned ink".into());
    }
    Ok(())
}

fn test_multilingual_ltr_scripts(geom: Geom) -> Result<(), String> {
    let shot = Shot::new(
        geom,
        24,
        6,
        &format!(
            "{HIDE_CURSOR}\
             \u{65E5}\u{672C}\u{8A9E}\u{30AB}\u{30CA}\r\n\
             \u{D55C}\u{AE00}\u{D14C}\u{C2A4}\u{D2B8}\r\n\
             \u{041F}\u{0440}\u{0438}\u{0432}\u{0435}\u{0442}\r\n\
             \u{0395}\u{03BB}\u{03BB}\u{03B7}\u{03BD}\u{03B9}\u{03BA}\u{03AC}\r\n\
             \u{0928}\u{092E}\u{0938}\u{094D}\u{0924}\u{0947}\r\n\
             \u{0E2A}\u{0E27}\u{0E31}\u{0E2A}\u{0E14}\u{0E35}"
        ),
    );
    for (row, name) in [
        (0, "CJK/Kana"),
        (1, "Hangul"),
        (2, "Cyrillic"),
        (3, "Greek"),
        (4, "Devanagari"),
        (5, "Thai"),
    ] {
        let total_ink: u32 = (0..12).map(|c| shot.cell_ink(c, row)).sum();
        if total_ink < 100 {
            return Err(format!(
                "{name} row {row} drew too little ink ({total_ink} px)"
            ));
        }
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Tier 1: Regression coverage for main (204c422) — fallback breakout,
// blank Unicode spaces, Nerd Font PUA fallback & cell-box constraining
// ---------------------------------------------------------------------------

fn test_fallback_breakout_and_blank_spaces(geom: Geom) -> Result<(), String> {
    // 1. Fallback-run breakout: ASCII immediately after fallback symbol (`❯`, `⏻`)
    //    or NBSP must render with the exact same primary-font pixels as normal ASCII.
    let shot = Shot::new(
        geom,
        20,
        2,
        &format!("{HIDE_CURSOR}\u{276F}\u{00A0}why why\r\n\u{23FB}why why"),
    );
    if !same_crop(&shot.crop(2, 0, 3), &shot.crop(6, 0, 3)) {
        return Err("ASCII after `❯`+NBSP stayed stuck in fallback font instead of primary".into());
    }
    // Compare `hy` (cols 2..4 vs 6..8) in the same contiguous word after `⏻` so
    // proportional Apple Symbols overhang from col 0 into col 1 on hosts without
    // Nerd Fonts does not produce a false pixel diff when `why` is in primary font.
    if !same_crop(&shot.crop(2, 1, 2), &shot.crop(6, 1, 2)) {
        return Err(
            "ASCII immediately after `⏻` stayed stuck in fallback font instead of primary".into(),
        );
    }

    // 2. Blank Unicode spaces emit zero ink and preserve alignment.
    let spaces = Shot::new(
        geom,
        20,
        1,
        &format!("{HIDE_CURSOR}A\u{00A0}\u{2000}\u{2003}\u{2009}\u{202F}\u{205F}B\u{3000}C"),
    );
    for col in [1, 2, 3, 4, 5, 6, 8, 9] {
        if spaces.cell_ink(col, 0) != 0 {
            return Err(format!("blank Unicode space at col {col} drew ink"));
        }
    }
    if spaces.cell_ink(0, 0) == 0 || spaces.cell_ink(7, 0) == 0 || spaces.cell_ink(10, 0) == 0 {
        return Err("boundary ASCII around blank Unicode spaces missing ink".into());
    }
    Ok(())
}

fn test_nerd_font_fallback_and_family_switch(geom: Geom) -> Result<(), String> {
    // Verify spacing-insensitive family resolution (`set_font_family("Menlo")` vs default)
    // and PUA icon rendering containment without vertical overflow or clipping crash.
    let mut shot = Shot::new(
        geom,
        16,
        2,
        &format!("{HIDE_CURSOR}A \u{E0A0} \u{F07B} B\r\n|0123456789|"),
    );
    // Boundary ASCII must stay completely intact regardless of whether Nerd Fonts are installed.
    if shot.cell_ink(0, 0) == 0 || shot.cell_ink(6, 0) == 0 {
        return Err("ASCII around Nerd Font PUA icons lost ink".into());
    }
    // Cell 1 and cell 3 are spaces flanking PUA icons: icons must not spill wildly across whole neighbor cells.
    if shot.cell_ink(1, 0) > (geom.cw * geom.ch) / 3 {
        return Err("PUA icon spilled excessively into left neighbor cell".into());
    }
    // Live `set_font_family` round-trip must succeed and keep rendering crisp.
    let _ = shot.surface.set_font_family(Some("Menlo"));
    shot.rerender(true);
    if shot.cell_ink(0, 0) == 0 {
        return Err("surface lost glyph ink after set_font_family".into());
    }
    Ok(())
}

fn test_programming_ligatures_and_toggle(geom: Geom) -> Result<(), String> {
    // Render coding operator sequences (`-> != === <=`) alongside plain ASCII text
    // using a ligature-capable font (`JetBrainsMono Nerd Font Mono` when installed)
    // and verify that toggling `set_ligatures(false)` changes the operator pixels
    // while leaving plain prose bit-for-bit identical.
    let mut shot = Shot::new(geom, 24, 4, HIDE_CURSOR);
    let _ = shot
        .surface
        .set_font_family(Some("JetBrainsMono Nerd Font Mono"));
    shot.surface.set_ligatures(true);
    shot.feed_and_render("\x1b[2J\x1b[H-> != === <=\r\nhello world 1234", true);
    let ops_lig = shot.crop(0, 0, 14);
    let prose_lig = shot.crop(0, 1, 16);

    shot.surface.set_ligatures(false);
    shot.rerender(true);
    let ops_plain = shot.crop(0, 0, 14);
    let prose_plain = shot.crop(0, 1, 16);

    // Plain ASCII prose must be 100% identical with ligatures on vs off.
    let prose_diff = differing_pixels(&prose_lig, &prose_plain, 0);
    if prose_diff != 0 {
        return Err(format!(
            "plain ASCII prose differed by {prose_diff} pixels when toggling ligatures"
        ));
    }
    // If JetBrains Mono is installed, operator sequences must visually ligate.
    let has_jetbrains =
        nd7_render::font::FontEngine::new(FONT_PT, SCALE, Some("JetBrainsMono Nerd Font Mono"))
            .active_font_files()
            .iter()
            .any(|(p, _)| {
                p.to_string_lossy()
                    .to_ascii_lowercase()
                    .contains("jetbrains")
            });
    if has_jetbrains {
        let ops_diff = differing_pixels(&ops_lig, &ops_plain, 0);
        if ops_diff == 0 {
            return Err(
                "JetBrains Mono is installed, but `-> != === <=` rendered identical pixels with ligatures on vs off"
                    .into(),
            );
        }
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Tier 1: Built-in Geometric Sprites (Box, Blocks, Braille, Powerline Extra, Sextants)
// ---------------------------------------------------------------------------

fn test_all_128_box_drawing_and_tiling(geom: Geom) -> Result<(), String> {
    // Render all 128 box-drawing codepoints U+2500..=U+257F on a 16x8 grid.
    let mut s = String::from(HIDE_CURSOR);
    for row in 0..8u32 {
        for col in 0..16u32 {
            let cp = 0x2500 + row * 16 + col;
            s.push(char::from_u32(cp).unwrap());
        }
        if row < 7 {
            s.push_str("\r\n");
        }
    }
    let all = Shot::new(geom, 16, 8, &s);
    for row in 0..8u32 {
        for col in 0..16u32 {
            if all.cell_ink(col, row) == 0 {
                let cp = 0x2500 + row * 16 + col;
                return Err(format!("box-drawing char U+{cp:04X} drew zero ink"));
            }
        }
    }

    // Seamless horizontal & vertical continuity for light, heavy, double lines + unbroken `╪`/`╫`.
    let tile = Shot::new(
        geom,
        8,
        4,
        &format!(
            "{HIDE_CURSOR}\
             \u{2501}\u{2501}\u{2501}\u{2501}\r\n\
             \u{2550}\u{2550}\u{2550}\u{2550}\r\n\
             \u{2503} \u{2551} \u{256A}\r\n\
             \u{2503} \u{2551} \u{2502}"
        ),
    );
    // Heavy horizontal `━━━━`: unbroken row across 4 cells.
    let (x0, y0) = tile.cell_origin(0, 0);
    let span = 4 * geom.cw;
    let best_h = (y0..y0 + geom.ch)
        .map(|y| (x0..x0 + span).filter(|&x| tile.inked(x, y)).count() as u32)
        .max()
        .unwrap_or(0);
    if best_h < span {
        return Err(format!("heavy horizontal ━━━━ broke: {best_h}/{span} px"));
    }
    // Double horizontal `════`: at least TWO distinct unbroken rows separated by an uninked gap.
    let (x1, y1) = tile.cell_origin(0, 1);
    let full_rows: Vec<u32> = (y1..y1 + geom.ch)
        .filter(|&y| (x1..x1 + span).all(|x| tile.inked(x, y)))
        .collect();
    let has_gap = full_rows.windows(2).any(|w| w[1] > w[0] + 1);
    if full_rows.len() < 2 || !has_gap {
        return Err(format!(
            "double horizontal ════ did not render two unbroken parallel strokes (rows={full_rows:?})"
        ));
    }
    // Vertical heavy `┃` and double `║` across rows 2..4.
    let (vx, vy) = tile.cell_origin(0, 2);
    let vspan = 2 * geom.ch;
    let best_vh = (vx..vx + geom.cw)
        .map(|x| (vy..vy + vspan).filter(|&y| tile.inked(x, y)).count() as u32)
        .max()
        .unwrap_or(0);
    if best_vh < vspan {
        return Err(format!(
            "heavy vertical ┃ broke across rows: {best_vh}/{vspan}"
        ));
    }
    // `╪` (row 2 col 4) stacked above `│` (row 3 col 4): single vertical stroke stays unbroken.
    let (cx, cy) = tile.cell_origin(4, 2);
    let best_cross = (cx..cx + geom.cw)
        .map(|x| (cy..cy + vspan).filter(|&y| tile.inked(x, y)).count() as u32)
        .max()
        .unwrap_or(0);
    if best_cross < vspan {
        return Err(format!(
            "╪ crossing broke its vertical light stroke ({best_cross}/{vspan})"
        ));
    }
    Ok(())
}

fn test_all_32_block_elements_and_shades(geom: Geom) -> Result<(), String> {
    // Complement pairs: (▀,▄), (▌,▐), (▘,▟), (▚,▞), (▁,▔? no: ▁ is bottom 1/8, ▇ is bottom 7/8).
    let shot = Shot::new(
        geom,
        16,
        2,
        &format!(
            "{HIDE_CURSOR}\
             \u{2580}\u{2584}\u{258C}\u{2590}\u{2598}\u{259F}\u{259A}\u{259E}\r\n\
             \u{2591}\u{2592}\u{2593}\u{2588}"
        ),
    );
    let area = geom.cw * geom.ch;
    for (a, b, label) in [(0, 1, "▀+▄"), (2, 3, "▌+▐"), (4, 5, "▘+▟"), (6, 7, "▚+▞")]
    {
        let (ax, ay) = shot.cell_origin(a, 0);
        let (bx, by) = shot.cell_origin(b, 0);
        let mut exact = 0u32;
        for dy in 0..geom.ch {
            for dx in 0..geom.cw {
                let ia = shot.inked(ax + dx, ay + dy);
                let ib = shot.inked(bx + dx, by + dy);
                if ia ^ ib {
                    exact += 1;
                }
            }
        }
        if exact != area {
            return Err(format!(
                "block complement pair {label} overlapped or left gaps ({exact}/{area} XOR pixels)"
            ));
        }
    }

    // Shades `░ < ▒ < ▓ < █`: strictly increasing average luminance.
    let mut prev = 0.0f64;
    for (col, name) in [(0, "░"), (1, "▒"), (2, "▓"), (3, "█")] {
        let (ox, oy) = shot.cell_origin(col, 1);
        let mut sum = 0.0f64;
        for dy in 0..geom.ch {
            for dx in 0..geom.cw {
                let p = shot.rgba(ox + dx, oy + dy);
                sum += f64::from(p[0]) + f64::from(p[1]) + f64::from(p[2]);
            }
        }
        let avg = sum / f64::from(area);
        if avg <= prev + 5.0 {
            return Err(format!(
                "shade {name} average luminance {avg:.1} not strictly greater than previous {prev:.1}"
            ));
        }
        prev = avg;
    }
    Ok(())
}

fn test_braille_256_dot_grid(geom: Geom) -> Result<(), String> {
    // U+2800 (blank), U+28FF (all 8 dots), and 4 corner dots:
    // bit 0 = U+2801 (top-left), bit 3 = U+2808 (top-right),
    // bit 6 = U+2840 (bottom-left), bit 7 = U+2880 (bottom-right).
    let shot = Shot::new(
        geom,
        12,
        1,
        &format!("{HIDE_CURSOR}\u{2800}\u{28FF} \u{2801}\u{2808}\u{2840}\u{2880}"),
    );
    if shot.cell_ink(0, 0) != 0 {
        return Err("Braille blank U+2800 drew ink".into());
    }
    let full_ink = shot.cell_ink(1, 0);
    if full_ink < 32 {
        return Err(format!(
            "Braille full U+28FF drew too little ink ({full_ink} px)"
        ));
    }
    // Check horizontal mirror symmetry between U+2801 (TL) and U+2808 (TR),
    // and between U+2840 (BL) and U+2880 (BR).
    if !same_crop(
        &shot.crop(3, 0, 1),
        &mirror_crop_h(&shot.crop(4, 0, 1), geom.cw),
    ) {
        return Err("Braille U+2801 (dot 1) is not the horizontal mirror of U+2808 (dot 4) — font fallback instead of symmetric cell grid".into());
    }
    if !same_crop(
        &shot.crop(5, 0, 1),
        &mirror_crop_h(&shot.crop(6, 0, 1), geom.cw),
    ) {
        return Err("Braille U+2840 (dot 7) is not the horizontal mirror of U+2880 (dot 8)".into());
    }
    // Verify vertical placement: dot 1 in top half only, dot 7 in bottom half only.
    let half_h = geom.ch / 2;
    if shot.ink_in(3, 0, 0, 0, geom.cw / 2, half_h) == 0
        || shot.ink_in(3, 0, 0, half_h, geom.cw, geom.ch) != 0
    {
        return Err("Braille dot 1 (U+2801) not confined to top-left quadrant".into());
    }
    if shot.ink_in(5, 0, 0, half_h, geom.cw / 2, geom.ch) == 0
        || shot.ink_in(5, 0, 0, 0, geom.cw, half_h) != 0
    {
        return Err("Braille dot 7 (U+2840) not confined to bottom-left quadrant".into());
    }
    Ok(())
}

fn test_powerline_extra_diagonals(geom: Geom) -> Result<(), String> {
    // U+E0B8 (lower-left triangle), U+E0BA (lower-right), U+E0BC (upper-left), U+E0BE (upper-right)
    // plus hairlines E0B9, E0BB, E0BD, E0BF.
    let shot = Shot::new(
        geom,
        12,
        1,
        &format!("{HIDE_CURSOR}\u{E0B8}\u{E0BA}\u{E0BC}\u{E0BE}\u{E0B9}\u{E0BB}\u{E0BD}\u{E0BF}"),
    );
    let area = geom.cw * geom.ch;
    for (col, cp) in [(0, 0xE0B8), (1, 0xE0BA), (2, 0xE0BC), (3, 0xE0BE)] {
        let ink = shot.cell_ink(col, 0);
        if ink * 3 < area {
            return Err(format!(
                "Powerline Extra U+{cp:04X} solid triangle covered only {ink}/{area} px"
            ));
        }
    }
    // E0B8 mirrored horizontally == E0BA; E0B8 mirrored vertically == E0BC; E0BC mirrored horizontally == E0BE.
    if !same_crop(
        &shot.crop(0, 0, 1),
        &mirror_crop_h(&shot.crop(1, 0, 1), geom.cw),
    ) {
        return Err("Powerline Extra U+E0BA is not the horizontal mirror of U+E0B8".into());
    }
    if !same_crop(
        &shot.crop(0, 0, 1),
        &mirror_crop_v(&shot.crop(2, 0, 1), geom.cw),
    ) {
        return Err("Powerline Extra U+E0BC is not the vertical mirror of U+E0B8".into());
    }
    if !same_crop(
        &shot.crop(2, 0, 1),
        &mirror_crop_h(&shot.crop(3, 0, 1), geom.cw),
    ) {
        return Err("Powerline Extra U+E0BE is not the horizontal mirror of U+E0BC".into());
    }
    for col in 4..8 {
        if shot.cell_ink(col, 0) == 0 {
            return Err(format!(
                "Powerline Extra hairline at col {col} drew zero ink"
            ));
        }
    }
    Ok(())
}

fn test_legacy_computing_sextants(geom: Geom) -> Result<(), String> {
    // 60 sextants U+1FB00..=U+1FB3B: bit pattern `p` and `63 - p` are exact cell complements.
    // Specifically U+1FB00 (mask 0b000001 = top-left sextant) + U+1FB3B (mask 0b111110 = all other 5)
    // and U+1FB0F (left-top+left-mid+right-mid = 0b010101? Check complementary indices 0 and 59, 1 and 58...).
    // In Unicode, sextants U+1FB00..=U+1FB3B skip masks 0 (space), 21 (▌), 42 (▐), 63 (█),
    // which are symmetric under `m -> 63 - m`! Therefore index `i` and index `59 - i` are ALWAYS exact complements!
    let mut s = String::from(HIDE_CURSOR);
    for i in 0..60u32 {
        s.push(char::from_u32(0x1FB00 + i).unwrap());
    }
    let shot = Shot::new(geom, 20, 3, &s);
    let area = geom.cw * geom.ch;

    for i in 0..30u32 {
        let j = 59 - i;
        let (ax, ay) = shot.cell_origin(i % 20, i / 20);
        let (bx, by) = shot.cell_origin(j % 20, j / 20);
        let mut xor_px = 0u32;
        for dy in 0..geom.ch {
            for dx in 0..geom.cw {
                if shot.inked(ax + dx, ay + dy) ^ shot.inked(bx + dx, by + dy) {
                    xor_px += 1;
                }
            }
        }
        if xor_px != area {
            return Err(format!(
                "sextant complement pair U+{:04X} + U+{:04X} covered {xor_px}/{area} XOR pixels",
                0x1FB00 + i,
                0x1FB00 + j
            ));
        }
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Tier 1: Viewport, Margins, Alt-Screen, Reflow, Opacity, DPI/Zoom
// ---------------------------------------------------------------------------

fn test_decstbm_and_decslrm_margins(geom: Geom) -> Result<(), String> {
    // 10x5 grid: set top/bottom margins rows 2..4 and left/right margins cols 3..8.
    let mut shot = Shot::new(
        geom,
        10,
        5,
        &format!(
            "{HIDE_CURSOR}\
             TTTTTTTTTT\r\n\
             LL111111RR\r\n\
             LL222222RR\r\n\
             LL333333RR\r\n\
             BBBBBBBBBB"
        ),
    );
    let top_before = shot.crop(0, 0, 10);
    let bot_before = shot.crop(0, 4, 10);
    let left_before = shot.crop(0, 1, 2);
    let right_before = shot.crop(8, 1, 2);

    // Enable DECSLRM (?69h), set DECSTBM 2;4 and DECSLRM 3;8, scroll up 1 line inside box.
    shot.feed_and_render("\x1b[?69h\x1b[2;4r\x1b[3;8s\x1b[4;3H\r\n444444", true);

    if !same_crop(&shot.crop(0, 0, 10), &top_before) {
        return Err("DECSTBM scroll corrupted top margin row".into());
    }
    if !same_crop(&shot.crop(0, 4, 10), &bot_before) {
        return Err("DECSTBM scroll corrupted bottom margin row".into());
    }
    if !same_crop(&shot.crop(0, 1, 2), &left_before) {
        return Err("DECSLRM scroll corrupted left margin columns".into());
    }
    if !same_crop(&shot.crop(8, 1, 2), &right_before) {
        return Err("DECSLRM scroll corrupted right margin columns".into());
    }
    // Inside box: row 1 cols 2..8 should now hold "222222", row 3 cols 2..8 should hold "444444".
    let ref2 = Shot::new(geom, 10, 1, &format!("{HIDE_CURSOR}  222222  "));
    let ref4 = Shot::new(geom, 10, 1, &format!("{HIDE_CURSOR}  444444  "));
    if !same_crop(&shot.crop(2, 1, 6), &ref2.crop(2, 0, 6)) {
        return Err("inner margin row 1 did not scroll up to '222222'".into());
    }
    if !same_crop(&shot.crop(2, 3, 6), &ref4.crop(2, 0, 6)) {
        return Err("inner margin row 3 did not receive '444444'".into());
    }
    Ok(())
}

fn test_alt_screen_restores_primary_bit_for_bit(geom: Geom) -> Result<(), String> {
    let mut shot = Shot::new(
        geom,
        20,
        4,
        &format!(
            "{HIDE_CURSOR}\
             \x1b[32mPrimary line 1\x1b[0m\r\n\
             \x1b[44;37mPrimary line 2 \u{65E5}\x1b[0m\r\n\
             \u{250C}\u{2500}\u{2500}\u{2510} box"
        ),
    );
    let primary_px = shot.px.clone();

    shot.feed_and_render(
        "\x1b[?1049h\x1b[2J\x1b[1;1H\x1b[41;33mALT SCREEN TAKEOVER\x1b[0m",
        true,
    );
    if differing_pixels(&shot.px, &primary_px, 0) == 0 {
        return Err("entering alt screen did not change framebuffer".into());
    }

    shot.feed_and_render("\x1b[?1049l", true);
    let diff = differing_pixels(&shot.px, &primary_px, 0);
    if diff != 0 {
        return Err(format!(
            "exiting alt screen (?1049l) left {diff} differing pixels vs original primary screen"
        ));
    }
    Ok(())
}

fn test_resize_reflow_wide_and_styled(geom: Geom) -> Result<(), String> {
    // Write a 12-col styled line with wide CJK, shrink to 6 cols (soft-wraps), then widen back to 12.
    let mut shot = Shot::new(
        geom,
        12,
        4,
        &format!("{HIDE_CURSOR}\x1b[38;2;100;220;255mAB\u{65E5}\u{672C}CD\x1b[0m"),
    );
    let orig_row0 = shot.crop(0, 0, 8);

    // Narrow to 6 cols, render, then widen back to 12 cols.
    let narrow_w = geom.pad_x * 2 + 6 * geom.cw;
    let orig_w = geom.pad_x * 2 + 12 * geom.cw;
    let orig_h = geom.pad_y * 2 + 4 * geom.ch;
    shot.surface.resize(narrow_w, orig_h, SCALE);
    shot.rerender(true);
    shot.surface.resize(orig_w, orig_h, SCALE);
    shot.rerender(true);

    if !same_crop(&shot.crop(0, 0, 8), &orig_row0) {
        return Err("narrow->widen resize reflow corrupted styled CJK+ASCII row".into());
    }
    Ok(())
}

fn test_translucent_explicit_bg_matching_default(geom: Geom) -> Result<(), String> {
    // Default bg in Surface is RGB(0x11, 0x13, 0x18).
    // At opacity = 0.5:
    // - Cell 0 (default bg) must have alpha ~128.
    // - Cell 1 (explicit SGR 48;2;17;19;24 matching default_bg!) MUST be opaque (alpha = 255).
    // - Cell 2 (explicit SGR 48;2;40;120;200) MUST be opaque (alpha = 255).
    let shot = Shot::with_opts(
        geom,
        8,
        1,
        &format!("{HIDE_CURSOR} \x1b[48;2;17;19;24m \x1b[48;2;40;120;200m \x1b[0m"),
        true,
        0.5,
        SCALE,
        FONT_PT,
        None,
    );
    let sample_a = |col: u32| -> u8 {
        let (x, y) = shot.cell_origin(col, 0);
        shot.rgba(x + geom.cw / 2, y + geom.ch / 2)[3]
    };
    let a_default = sample_a(0);
    let a_explicit_same = sample_a(1);
    let a_explicit_blue = sample_a(2);

    if a_default.abs_diff(128) > 4 {
        return Err(format!(
            "default bg alpha at opacity=0.5 was {a_default}, expected ~128"
        ));
    }
    if a_explicit_blue != 255 {
        return Err(format!(
            "explicit blue bg alpha was {a_explicit_blue}, expected 255"
        ));
    }
    if a_explicit_same != 255 {
        return Err(format!(
            "explicit SGR 48;2;17;19;24 matching default_bg had alpha={a_explicit_same}, expected opaque 255"
        ));
    }
    Ok(())
}

fn test_dpi_1x_vs_2x_and_zoom(geom: Geom) -> Result<(), String> {
    // 1x DPI headless surface must produce crisp non-empty output with ~half cell dimensions.
    let cfg_1x = SurfaceConfig {
        width_px: 400,
        height_px: 200,
        scale_factor: 1.0,
        font_size_pt: FONT_PT,
        ..SurfaceConfig::default()
    };
    let mut s1 = Surface::new_headless(cfg_1x, Box::new(NullHost));
    s1.feed(format!("{HIDE_CURSOR}Hello \u{250C}\u{2500}\u{2510} \u{65E5}").as_bytes());
    s1.render(true).expect("1x render");
    s1.wait_gpu_idle();
    let g1 = s1.cell_grid_size();
    let (w1, _, px1) = s1.readback().expect("1x readback");
    if g1.cell_width_px >= geom.cw || g1.cell_height_px >= geom.ch {
        return Err(format!(
            "1x cell {}x{} not smaller than 2x cell {}x{}",
            g1.cell_width_px, g1.cell_height_px, geom.cw, geom.ch
        ));
    }
    let bg1 = [px1[2], px1[1], px1[0]];
    let inked1 = px1
        .as_chunks::<4>()
        .0
        .iter()
        .filter(|p| {
            p[2].abs_diff(bg1[0]) > INK_DELTA
                || p[1].abs_diff(bg1[1]) > INK_DELTA
                || p[0].abs_diff(bg1[2]) > INK_DELTA
        })
        .count();
    if inked1 == 0 || w1 != 400 {
        return Err("1x DPI render produced empty output".into());
    }

    // Zoom in from 13pt -> 20pt must increase cell pixel size and render cleanly.
    let mut zoomed = Shot::new(geom, 16, 4, &format!("{HIDE_CURSOR}ZoomTest 123"));
    let before_g = zoomed.surface.cell_grid_size();
    let after_g = zoomed.surface.set_font_size(20.0);
    if after_g.cell_width_px <= before_g.cell_width_px
        || after_g.cell_height_px <= before_g.cell_height_px
    {
        return Err("set_font_size(20.0) did not enlarge cell geometry".into());
    }
    zoomed.rerender(true);
    let inked_z = zoomed
        .px
        .as_chunks::<4>()
        .0
        .iter()
        .filter(|p| {
            p[2].abs_diff(zoomed.bg[0]) > INK_DELTA
                || p[1].abs_diff(zoomed.bg[1]) > INK_DELTA
                || p[0].abs_diff(zoomed.bg[2]) > INK_DELTA
        })
        .count();
    if inked_z == 0 {
        return Err("zoomed surface rendered empty frame".into());
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Tier 2: Differential / Metamorphic GPU Framebuffer Oracles
// ---------------------------------------------------------------------------

fn test_oracle_incremental_vs_cold_fresh(geom: Geom) -> Result<(), String> {
    // Replay 50 diverse TUI/VT mutations into a live incremental Surface.
    // After EVERY step, construct a brand-new cold Surface, replay the exact
    // same cumulative byte stream + focus + selection state, and assert
    // 0 differing pixels across the entire Metal framebuffer!
    let cols = 32u16;
    let rows = 8u16;
    let width_px = geom.pad_x * 2 + u32::from(cols) * geom.cw;
    let height_px = geom.pad_y * 2 + u32::from(rows) * geom.ch;

    let make_surface = || {
        Surface::new_headless(
            SurfaceConfig {
                width_px,
                height_px,
                scale_factor: SCALE,
                font_size_pt: FONT_PT,
                ..SurfaceConfig::default()
            },
            Box::new(NullHost),
        )
    };

    #[derive(Clone)]
    enum Step {
        Feed(&'static str),
        Focus(bool),
        SelectAll,
        ClearSelection,
    }

    let steps: Vec<Step> = vec![
        Step::Feed("Line 0: plain ASCII\r\n"),
        Step::Feed("\x1b[1;32mLine 1: bold green\x1b[0m\r\n"),
        Step::Feed("\x1b[4:3;58;2;255;80;80mLine 2: curly red\x1b[0m\r\n"),
        Step::Feed("Line 3: CJK \u{65E5}\u{672C}\u{8A9E} + \u{1F680}\r\n"),
        Step::Feed("Line 4: \u{250C}\u{2500}\u{2500}\u{2510} \u{28FF}\u{2588}\r\n"),
        Step::Feed("Line 5: \x1b[7minverse\x1b[0m \x1b[2mfaint\x1b[0m\r\n"),
        Step::Feed("Line 6: \x1b[8;4;9mhidden\x1b[0m visible\r\n"),
        Step::Feed("Line 7: cursor move"),
        // Single-row edits & cursor hops
        Step::Feed("\x1b[1;9H\x1b[33mEDITED\x1b[0m"),
        Step::Feed("\x1b[4;13H"), // cursor onto wide head '日'
        Step::Feed("\x1b[4;14H"), // cursor onto wide tail of '日'
        Step::Focus(false),
        Step::Focus(true),
        Step::Feed("\x1b[6 q"),  // bar cursor
        Step::Feed("\x1b[4 q"),  // underline cursor
        Step::Feed("\x1b[2 q"),  // block cursor
        Step::Feed("\x1b[?25l"), // hide cursor
        Step::Feed("\x1b[?25h"), // show cursor
        // Selection toggle
        Step::SelectAll,
        Step::Feed("\x1b[2;1HUpdated while selected"),
        Step::ClearSelection,
        // Live palette & dynamic color mutations
        Step::Feed("\x1b]4;2;rgb:00/cc/ff\x07"),
        Step::Feed("\x1b]10;rgb:ee/ff/ee\x07"),
        Step::Feed("\x1b]11;rgb:18/14/22\x07"),
        Step::Feed("\x1b]12;rgb:ff/aa/00\x07"),
        Step::Feed("\x1b[?5h"), // DECSCNM on
        Step::Feed("\x1b[?5l"), // DECSCNM off
        Step::Feed("\x1b]104\x07\x1b]110\x07\x1b]111\x07\x1b]112\x07"),
        // DECSTBM scroll region edits
        Step::Feed("\x1b[2;6r\x1b[6;1H\r\nScrolled inside 2..6"),
        Step::Feed("\r\nScrolled again \x1b[48;2;40;20;80mBCE\x1b[K\x1b[0m"),
        Step::Feed("\x1b[r"), // reset scroll region
        // Alt screen round-trip
        Step::Feed("\x1b[?1049h\x1b[2J\x1b[1;1H\x1b[44;37mALT SCREEN FRAME\x1b[0m"),
        Step::Feed("\r\n\x1b[31mAlt row 2\x1b[0m"),
        Step::Feed("\x1b[?1049l"),
        // Scrollback push
        Step::Feed("\x1b[8;1H\r\nSB 1\r\nSB 2\r\nSB 3"),
        // Soft-wrapped paragraph edit (wrap row 0 -> row 1)
        Step::Feed("\x1b[2J\x1b[1;1H0123456789abcdef0123456789abcdefWRAP_CONT_\u{65E5}"),
        Step::Feed("\x1b[2;5HEDIT"),
        // Wide char half-overwrite
        Step::Feed("\x1b[4;1H\u{65E5}\u{672C}\x1b[4;2HX"),
        Step::Feed("\x1b[4;3HY"),
        // VS15 / VS16 transitions on same row
        Step::Feed("\x1b[5;1H\x1b[32m\u{2665}\u{FE0E}\x1b[0m \u{2665}\u{FE0F} \u{2713}"),
        Step::Feed("\x1b[5;1H\x1b[31m\u{2665}\u{FE0E}\x1b[0m"),
        // Overline + strikethrough + dotted/dashed/double underlines
        Step::Feed("\x1b[6;1H\x1b[4:2mD\x1b[4:4mT\x1b[4:5mS\x1b[9mK\x1b[53mO\x1b[0m"),
        Step::Feed("\x1b[6;2H\x1b[4:1m!\x1b[0m"),
        // Empty / unchanged frame re-render
        Step::Feed(""),
        Step::Focus(false),
        Step::Focus(true),
        // BCE clear screen
        Step::Feed("\x1b[48;2;12;34;56m\x1b[2J\x1b[1;1HFinal clean frame"),
        Step::Feed("\x1b[0m\r\nDone!"),
        Step::SelectAll,
        Step::ClearSelection,
    ];

    let mut live = make_surface();
    let mut history = Vec::<u8>::new();
    let mut focused = true;
    let mut selected = false;

    for (i, step) in steps.iter().enumerate() {
        match *step {
            Step::Feed(s) => {
                history.extend_from_slice(s.as_bytes());
                live.feed(s.as_bytes());
            }
            Step::Focus(f) => {
                focused = f;
                live.handle_focus(f);
            }
            Step::SelectAll => {
                selected = true;
                live.select_all();
            }
            Step::ClearSelection => {
                selected = false;
                live.clear_selection();
            }
        }
        live.render(false).expect("live render");
        live.wait_gpu_idle();
        let (_, _, live_px) = live.readback().expect("live readback");

        let mut cold = make_surface();
        cold.handle_focus(focused);
        cold.feed(&history);
        if selected {
            cold.select_all();
        }
        cold.render(true).expect("cold render");
        cold.wait_gpu_idle();
        let (_, _, cold_px) = cold.readback().expect("cold readback");

        let diff = differing_pixels(&live_px, &cold_px, 0);
        if diff != 0 {
            return Err(format!(
                "step {i}: incremental live surface differed from cold fresh surface by {diff} pixels"
            ));
        }
    }
    Ok(())
}

fn test_oracle_fast_path_vs_shaped_path(geom: Geom) -> Result<(), String> {
    // Every row has 28 cells of identical ASCII + all SGR styles + truecolor + box + blocks + Braille.
    // Surface A leaves cols 28..30 blank (takes `build_fast_row`).
    // Surface B appends `\u{00E9}` ('é') at col 29 of every row (forces `build_shaped_row`).
    let rows_content = [
        "Plain ASCII 0123456789 !@#",
        "\x1b[1mBold\x1b[0m \x1b[3mItal\x1b[0m \x1b[1;3mBI\x1b[0m \x1b[2mFaint\x1b[0m",
        "\x1b[4:1mS\x1b[4:2mD\x1b[4:3mC\x1b[4:4mT\x1b[4:5mH\x1b[0m \x1b[9mStr\x1b[0m \x1b[53mOvr\x1b[0m",
        "\x1b[7mInverse\x1b[0m \x1b[8;4;9mHid\x1b[0m \x1b[48;2;30;80;150;38;2;255;220;0mRGB\x1b[0m",
        "\u{250C}\u{2500}\u{252C}\u{2500}\u{2510} \u{2588}\u{2580}\u{2584}\u{2591}\u{2592}\u{2593} \u{E0B0}\u{E0B2}\u{28FF}",
    ];
    let mut fast_stream = String::from(HIDE_CURSOR);
    let mut shaped_stream = String::from(HIDE_CURSOR);
    for (r, line) in rows_content.iter().enumerate() {
        let _ = write!(fast_stream, "\x1b[{};1H{line}", r + 1);
        let _ = write!(
            shaped_stream,
            "\x1b[{};1H{line}\x1b[{};30H\u{00E9}",
            r + 1,
            r + 1
        );
    }

    let fast = Shot::new(geom, 30, 5, &fast_stream);
    let shaped = Shot::new(geom, 30, 5, &shaped_stream);

    for r in 0..5u32 {
        let a = fast.crop(0, r, 28);
        let b = shaped.crop(0, r, 28);
        let diff = differing_pixels(&a, &b, 0);
        if diff != 0 {
            return Err(format!(
                "row {r}: build_fast_row and build_shaped_row differed by {diff} pixels across cols 0..28"
            ));
        }
    }
    Ok(())
}

fn test_oracle_shared_context_vs_standalone(geom: Geom) -> Result<(), String> {
    let payload = format!(
        "{HIDE_CURSOR}{M2027}\
         \x1b[1;32mShared Context Oracle\x1b[0m \u{65E5}\u{672C} \u{1F680}\r\n\
         \x1b[4:3;58;2;255;60;60mCurly\x1b[0m \u{250C}\u{2500}\u{2510} \u{28FF} \x1b[32m\u{2713}\x1b[0m"
    );
    let cols = 30u16;
    let rows = 3u16;
    let cfg = SurfaceConfig {
        width_px: geom.pad_x * 2 + u32::from(cols) * geom.cw,
        height_px: geom.pad_y * 2 + u32::from(rows) * geom.ch,
        scale_factor: SCALE,
        font_size_pt: FONT_PT,
        ..SurfaceConfig::default()
    };

    let mut standalone = Surface::new_headless(cfg.clone(), Box::new(NullHost));
    standalone.feed(payload.as_bytes());
    standalone.render(true).expect("standalone render");
    standalone.wait_gpu_idle();
    let (_, _, solo_px) = standalone.readback().expect("standalone readback");

    let ctx = RenderContext::new();
    let mut pane_a = Surface::new_headless_shared(ctx.clone(), cfg.clone(), Box::new(NullHost));
    let mut pane_b = Surface::new_headless_shared(ctx, cfg, Box::new(NullHost));

    // Pane B zooms to 28pt and floods diverse CJK/symbols/emoji to force shared atlas growth.
    let _ = pane_b.set_font_size(28.0);
    let mut flood = String::from(HIDE_CURSOR);
    for cp in 0x4E00..0x4E80u32 {
        if let Some(c) = char::from_u32(cp) {
            flood.push(c);
        }
    }
    pane_b.feed(flood.as_bytes());
    pane_b.render(true).expect("pane_b render");

    // Pane A renders the exact same payload and must match standalone bit-for-bit.
    pane_a.feed(payload.as_bytes());
    pane_a.render(true).expect("pane_a render");
    pane_a.wait_gpu_idle();
    let (_, _, shared_px) = pane_a.readback().expect("pane_a readback");

    let diff = differing_pixels(&solo_px, &shared_px, 0);
    if diff != 0 {
        return Err(format!(
            "shared RenderContext pane differed from standalone by {diff} pixels after sibling zoom & atlas growth"
        ));
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Tier 3: Real-World TUI Torture Captures
// ---------------------------------------------------------------------------

fn test_tui_real_world_screens(geom: Geom) -> Result<(), String> {
    // 1. Neovim split: line numbers, syntax highlight, red curly LSP diagnostic, unbroken `│` split, statusline.
    let nvim = Shot::new(
        geom,
        40,
        4,
        &format!(
            "{HIDE_CURSOR}\
             \x1b[38;2;120;130;150m 1 \x1b[38;2;180;140;255mfn \x1b[0mmain() {{      \u{2502} \x1b[38;2;120;130;150m 1 \x1b[0mREADME.md\r\n\
             \x1b[38;2;120;130;150m 2 \x1b[0m  let \x1b[4:3;58;2;255;85;85mx\x1b[0m = 42;    \u{2502} \x1b[38;2;120;130;150m 2 \x1b[0m# Aim\r\n\
             \x1b[38;2;120;130;150m 3 \x1b[0m}}                \u{2502} \x1b[38;2;120;130;150m 3 \x1b[0mFast GPU\r\n\
             \x1b[48;2;40;50;80;38;2;240;240;255m NORMAL \x1b[48;2;30;34;48m main.rs           1:1        \x1b[0m"
        ),
    );
    // Split `│` at col 20 across rows 0..3 must be unbroken vertically.
    let (sx, sy) = nvim.cell_origin(20, 0);
    let vspan = 3 * geom.ch;
    let split_best = (sx..sx + geom.cw)
        .map(|x| (sy..sy + vspan).filter(|&y| nvim.inked(x, y)).count() as u32)
        .max()
        .unwrap_or(0);
    if split_best < vspan {
        return Err(format!(
            "Neovim vertical split │ broke ({split_best}/{vspan} px)"
        ));
    }
    // Red curly diagnostic on row 1 col 9 ('x').
    let (dx, dy) = nvim.cell_origin(9, 1);
    let has_red_curl = (dy + geom.ch / 2..dy + geom.ch).any(|y| {
        (dx..dx + geom.cw).any(|x| {
            let p = nvim.rgba(x, y);
            p[0] > 180 && p[1] < 110 && p[2] < 110
        })
    });
    if !has_red_curl {
        return Err("Neovim red curly diagnostic underline missing".into());
    }

    // 2. btop card: rounded border + Braille CPU sparkline + block memory bar.
    let btop = Shot::new(
        geom,
        24,
        4,
        &format!(
            "{HIDE_CURSOR}\
             \u{256D}\u{2500} CPU \u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{256E}\r\n\
             \u{2502} \x1b[38;2;80;220;120m\u{2840}\u{28C0}\u{28E4}\u{28F6}\u{28FF}\u{28FF}\u{28F6}\u{28C0}\x1b[0m   42%     \u{2502}\r\n\
             \u{2502} MEM \x1b[38;2;90;170;255m\u{2588}\u{2588}\u{2588}\u{2588}\u{258C}\x1b[0m     56%  \u{2502}\r\n\
             \u{2570}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{256F}"
        ),
    );
    if btop.cell_ink(6, 1) == 0 || btop.cell_ink(7, 2) != geom.cw * geom.ch {
        return Err("btop Braille sparkline or block bar failed to render cleanly".into());
    }

    // 3. tmux multi-pane: double-line borders + Powerline bottom status bar.
    let tmux = Shot::new(
        geom,
        24,
        4,
        &format!(
            "{HIDE_CURSOR}\
             \u{2554}\u{2550}\u{2550}\u{2550}\u{2550}\u{2550}\u{2550}\u{2550}\u{2550}\u{2550}\u{2550}\u{2566}\u{2550}\u{2550}\u{2550}\u{2550}\u{2550}\u{2550}\u{2550}\u{2550}\u{2550}\u{2550}\u{2550}\u{2557}\r\n\
             \u{2551} pane 0   \u{2551} pane 1    \u{2551}\r\n\
             \u{255A}\u{2550}\u{2550}\u{2550}\u{2550}\u{2550}\u{2550}\u{2550}\u{2550}\u{2550}\u{2550}\u{2569}\u{2550}\u{2550}\u{2550}\u{2550}\u{2550}\u{2550}\u{2550}\u{2550}\u{2550}\u{2550}\u{2550}\u{255D}\r\n\
             \x1b[48;2;40;140;80;38;2;10;15;20m 0:zsh \x1b[48;2;30;35;50;38;2;40;140;80m\u{E0B0}\x1b[0m"
        ),
    );
    if tmux.cell_ink(11, 0) == 0 || tmux.cell_ink(11, 1) == 0 || tmux.cell_ink(11, 2) == 0 {
        return Err("tmux double-line center border missing ink".into());
    }
    if tmux.cell_ink(7, 3) == 0 {
        return Err("tmux Powerline status separator missing ink".into());
    }

    // 4. chafa half-block (`▀`) + sextant (`🬀`+`🬻`) truecolor checkerboard.
    let chafa = Shot::new(
        geom,
        8,
        1,
        &format!(
            "{HIDE_CURSOR}\
             \x1b[38;2;255;0;0;48;2;0;0;255m\u{2580}\
             \x1b[38;2;0;255;0;48;2;255;255;0m\u{1FB00}\x1b[0m"
        ),
    );
    let (cx0, cy0) = chafa.cell_origin(0, 0);
    let top0 = chafa.rgba(cx0 + geom.cw / 2, cy0 + geom.ch / 4);
    let bot0 = chafa.rgba(cx0 + geom.cw / 2, cy0 + (geom.ch * 3) / 4);
    assert_rgb_close(
        [top0[0], top0[1], top0[2]],
        [255, 0, 0],
        3,
        "chafa top half fg",
    )?;
    assert_rgb_close(
        [bot0[0], bot0[1], bot0[2]],
        [0, 0, 255],
        3,
        "chafa bot half bg",
    )?;
    let (cx1, cy1) = chafa.cell_origin(1, 0);
    let sex_tl = chafa.rgba(cx1 + 1, cy1 + 1);
    let sex_br = chafa.rgba(cx1 + geom.cw - 2, cy1 + geom.ch - 2);
    assert_rgb_close(
        [sex_tl[0], sex_tl[1], sex_tl[2]],
        [0, 255, 0],
        3,
        "chafa sextant TL fg",
    )?;
    assert_rgb_close(
        [sex_br[0], sex_br[1], sex_br[2]],
        [255, 255, 0],
        3,
        "chafa sextant BR bg",
    )?;

    // 5. starship prompt: Powerline Extra + green monochrome ✓ + red ✗ + green ♥+VS15 + color emoji 🚀.
    let starship = Shot::new(
        geom,
        24,
        1,
        &format!(
            "{HIDE_CURSOR}{M2027}\
             \x1b[48;2;50;80;140;38;2;255;255;255m aim \x1b[0;38;2;50;80;140m\u{E0B8}\x1b[0m \
             \x1b[38;2;0;240;60m\u{2713}\x1b[0m \x1b[38;2;240;40;40m\u{2717}\x1b[0m \
             \x1b[38;2;0;240;60m\u{2665}\u{FE0E}\x1b[0m \u{1F680}"
        ),
    );
    let ok_peak = starship
        .peak_ink_rgb(7, 0, starship.bg)
        .ok_or("starship green check drew no ink")?;
    if !(ok_peak[1] > 160 && ok_peak[0] < 60) {
        return Err(format!(
            "starship green ✓ did not tint green (got {ok_peak:?})"
        ));
    }
    let bad_peak = starship
        .peak_ink_rgb(9, 0, starship.bg)
        .ok_or("starship red x drew no ink")?;
    if !(bad_peak[0] > 160 && bad_peak[1] < 60) {
        return Err(format!(
            "starship red ✗ did not tint red (got {bad_peak:?})"
        ));
    }
    let heart_peak = starship
        .peak_ink_rgb(11, 0, starship.bg)
        .ok_or("starship green heart+VS15 drew no ink")?;
    if !(heart_peak[1] > 150 && heart_peak[0] < 60) {
        return Err(format!(
            "starship green ♥+VS15 did not tint green (got {heart_peak:?})"
        ));
    }
    if starship.cell_ink(13, 0) + starship.cell_ink(14, 0) == 0 {
        return Err("starship rocket emoji drew no ink".into());
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Harness
// ---------------------------------------------------------------------------

struct Check {
    name: &'static str,
    known_broken: bool,
    run: fn(Geom) -> Result<(), String>,
}

const CHECKS: &[Check] = &[
    // Tier 1: SGR, Colors, Dynamic Palette, BCE
    Check {
        name: "t1/sgr-bold-italic-matrix",
        known_broken: false,
        run: test_sgr_bold_italic_matrix,
    },
    Check {
        name: "t1/sgr-faint-and-inverse",
        known_broken: false,
        run: test_sgr_faint_and_inverse,
    },
    Check {
        name: "t1/sgr-invisible-hides-glyph-preserves-bg",
        known_broken: false,
        run: test_sgr_invisible_hides_glyph_preserves_bg,
    },
    Check {
        name: "t1/sgr-invisible-suppresses-decorations",
        known_broken: false,
        run: test_sgr_invisible_suppresses_decorations,
    },
    Check {
        name: "t1/sgr-underlines-and-decorations",
        known_broken: false,
        run: test_sgr_underlines_and_decorations,
    },
    Check {
        name: "t1/curly-underline-smooth-wave",
        known_broken: false,
        run: test_curly_underline_smooth_wave,
    },
    Check {
        name: "t1/sgr-partial-resets",
        known_broken: false,
        run: test_sgr_partial_resets,
    },
    Check {
        name: "t1/colors-colon-and-truecolor",
        known_broken: false,
        run: test_colors_colon_and_truecolor,
    },
    Check {
        name: "t1/dynamic-colors-osc-and-decscnm",
        known_broken: false,
        run: test_dynamic_colors_osc_and_decscnm,
    },
    Check {
        name: "t1/bce-background-color-erase",
        known_broken: false,
        run: test_bce_background_color_erase,
    },
    // Tier 1: Cursor & Focus
    Check {
        name: "t1/cursor-shapes-focus-and-visibility",
        known_broken: false,
        run: test_cursor_shapes_focus_and_visibility,
    },
    Check {
        name: "t1/cursor-on-wide-head-and-scrolloff",
        known_broken: false,
        run: test_cursor_on_wide_head_and_scrolloff,
    },
    Check {
        name: "t1/cursor-on-wide-tail-spans-two-cells",
        known_broken: false,
        run: test_cursor_on_wide_tail_spans_two_cells,
    },
    // Tier 1: Unicode, Emoji, Wide Boundaries, Multilingual, main (204c422) Regressions
    Check {
        name: "t1/bare-text-symbols-monochrome-tinted",
        known_broken: false,
        run: test_bare_text_symbols_monochrome_tinted,
    },
    Check {
        name: "t1/vs15-monochrome-vs16-color-emoji",
        known_broken: false,
        run: test_vs15_forces_monochrome_and_vs16_forces_color_emoji,
    },
    Check {
        name: "t1/keycap-zwj-flags-and-combining",
        known_broken: false,
        run: test_keycap_zwj_flags_and_combining,
    },
    Check {
        name: "t1/wide-char-margin-wrap-and-overwrite",
        known_broken: false,
        run: test_wide_char_margin_wrap_and_overwrite,
    },
    Check {
        name: "t1/multilingual-ltr-scripts",
        known_broken: false,
        run: test_multilingual_ltr_scripts,
    },
    Check {
        name: "t1/fallback-breakout-and-blank-spaces",
        known_broken: false,
        run: test_fallback_breakout_and_blank_spaces,
    },
    Check {
        name: "t1/nerd-font-fallback-and-family-switch",
        known_broken: false,
        run: test_nerd_font_fallback_and_family_switch,
    },
    // Tier 1: Built-in Geometric Sprites
    Check {
        name: "t1/all-128-box-drawing-and-tiling",
        known_broken: false,
        run: test_all_128_box_drawing_and_tiling,
    },
    Check {
        name: "t1/all-32-block-elements-and-shades",
        known_broken: false,
        run: test_all_32_block_elements_and_shades,
    },
    Check {
        name: "t1/braille-256-dot-grid",
        known_broken: false,
        run: test_braille_256_dot_grid,
    },
    Check {
        name: "t1/powerline-extra-diagonals",
        known_broken: false,
        run: test_powerline_extra_diagonals,
    },
    Check {
        name: "t1/legacy-computing-sextants",
        known_broken: false,
        run: test_legacy_computing_sextants,
    },
    // Tier 1: Viewport, Margins, Alt-Screen, Reflow, Opacity, DPI/Zoom
    Check {
        name: "t1/decstbm-and-decslrm-margins",
        known_broken: false,
        run: test_decstbm_and_decslrm_margins,
    },
    Check {
        name: "t1/alt-screen-restores-primary-bit-for-bit",
        known_broken: false,
        run: test_alt_screen_restores_primary_bit_for_bit,
    },
    Check {
        name: "t1/resize-reflow-wide-and-styled",
        known_broken: false,
        run: test_resize_reflow_wide_and_styled,
    },
    Check {
        name: "t1/translucent-explicit-bg-matching-default",
        known_broken: false,
        run: test_translucent_explicit_bg_matching_default,
    },
    Check {
        name: "t1/dpi-1x-vs-2x-and-zoom",
        known_broken: false,
        run: test_dpi_1x_vs_2x_and_zoom,
    },
    Check {
        name: "t1/programming-ligatures-and-toggle",
        known_broken: false,
        run: test_programming_ligatures_and_toggle,
    },
    // Tier 2: Differential / Metamorphic GPU Framebuffer Oracles
    Check {
        name: "t2/oracle-incremental-vs-cold-fresh-50-steps",
        known_broken: false,
        run: test_oracle_incremental_vs_cold_fresh,
    },
    Check {
        name: "t2/oracle-fast-path-vs-shaped-path",
        known_broken: false,
        run: test_oracle_fast_path_vs_shaped_path,
    },
    Check {
        name: "t2/oracle-shared-context-vs-standalone",
        known_broken: false,
        run: test_oracle_shared_context_vs_standalone,
    },
    // Tier 3: Real-World TUI Torture Captures
    Check {
        name: "t3/real-world-tui-screens",
        known_broken: false,
        run: test_tui_real_world_screens,
    },
];

fn main() {
    let Some(geom) = probe_geometry() else {
        println!("ghostty_parity: no GPU adapter on this machine, nothing to compare");
        return;
    };
    println!(
        "ghostty_parity: cell {}x{} px, padding {}x{}, scale {SCALE}, font {FONT_PT}pt\n",
        geom.cw, geom.ch, geom.pad_x, geom.pad_y
    );

    let (mut ok, mut broken, mut failed) = (0usize, 0usize, 0usize);
    for c in CHECKS {
        match ((c.run)(geom), c.known_broken) {
            (Ok(()), false) => {
                ok += 1;
                println!("  {:<48} ok", c.name);
            }
            (Err(why), true) => {
                broken += 1;
                println!("  {:<48} known broken: {why}", c.name);
            }
            (Ok(()), true) => {
                failed += 1;
                println!("  {:<48} FAIL: now passing, drop `known_broken`", c.name);
            }
            (Err(why), false) => {
                failed += 1;
                println!("  {:<48} FAIL: {why}", c.name);
            }
        }
    }

    println!(
        "\n{} checks: {ok} ok, {broken} known broken, {failed} failed",
        ok + broken + failed
    );
    if failed > 0 {
        std::process::exit(1);
    }
}
