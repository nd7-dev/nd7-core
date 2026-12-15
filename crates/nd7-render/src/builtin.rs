//! Box drawing, block elements and Powerline separators drawn by the renderer.
//!
//! These characters tile: a frame drawn with `─` and `│` has to join at cell
//! boundaries, and `█` has to leave no seam. A font cannot promise that, because
//! its glyphs are designed for one advance width and then scaled to whatever the
//! terminal's cell happens to be, and Powerline symbols are missing from most
//! fonts altogether. So this module rasterizes them at the exact cell size and
//! hands the result to the normal glyph path, which tints it with the cell's
//! foreground colour.
//!
//! Stroke rule: a light stroke is as thick as the font's underline, never
//! thinner than one physical pixel and never more than a quarter of the cell
//! width; a heavy stroke is twice that, capped at half the cell width; a double
//! line is two light strokes a light stroke apart. Every stroke is centred on
//! the cell's centre line and snapped to whole pixels, so the same character
//! inks the same columns in every cell it appears in.

use crate::atlas::{AtlasKind, CachedGlyph, GlyphAtlas, GlyphBitmap, GlyphKey};
use crate::font::CellMetrics;

/// `GlyphKey::font_idx` values reserved for this module. `FontEngine` numbers
/// its faces up from zero, so nothing else can claim the top slots.
const BUILTIN_FONT_IDX: u16 = u16::MAX;
const BUILTIN_SMP_FONT_IDX: u16 = u16::MAX - 1;
const BUILTIN_DECOR_FONT_IDX: u16 = u16::MAX - 2;

/// Samples per pixel axis for shapes with no exact area formula: curves,
/// diagonals and the Powerline triangles.
const SUPERSAMPLE: u32 = 8;

/// Arm weights of a box-drawing character.
const N: u8 = 0;
const L: u8 = 1;
const H: u8 = 2;
const D: u8 = 3;

/// Draw `cp` at the current cell size and cache it in the mask atlas, or return
/// `None` when this module does not cover `cp`.
///
/// The entry is keyed by the codepoint and the font size, which is what the cell
/// size is derived from; the atlas is cleared on a font size or scale change, so
/// no entry outlives the geometry it was drawn for.
/// Whether `cp` is drawn by this module instead of taken from a font.
#[inline]
pub(crate) const fn is_builtin(cp: u32) -> bool {
    matches!(
        cp,
        0x2500..=0x259F | 0x2800..=0x28FF | 0xE0B0..=0xE0BF | 0x1FB00..=0x1FB3B
    )
}

pub fn builtin_glyph(cp: u32, metrics: CellMetrics, atlas: &mut GlyphAtlas) -> Option<CachedGlyph> {
    if !is_builtin(cp) {
        return None;
    }
    if cp == 0x2800 {
        return Some(CachedGlyph::empty());
    }
    let cw = metrics.width_px.round().clamp(1.0, 255.0) as u16;
    let ch = metrics.height_px.round().clamp(1.0, 255.0) as u16;
    let (font_idx, glyph_id) = if cp >= 0x10000 {
        (BUILTIN_SMP_FONT_IDX, (cp - 0x10000) as u16)
    } else {
        (BUILTIN_FONT_IDX, cp as u16)
    };
    let key = GlyphKey {
        engine_id: (cw << 8) | ch,
        font_idx,
        glyph_id,
        size_q: (metrics.font_size_px * 4.0).round().clamp(16.0, 65000.0) as u16,
        synthetic_bold: false,
    };
    if let Some(cached) = atlas.get(&key) {
        return Some(cached);
    }

    let mut canvas = Canvas::new(metrics);
    canvas.draw(cp);
    Some(atlas.insert(
        key,
        GlyphBitmap {
            kind: AtlasKind::Mask,
            left: 0,
            // Placed so the bitmap's top-left corner lands on the cell's.
            top: metrics.baseline_px.round() as i32,
            width: canvas.w,
            height: canvas.h,
            pixels: &canvas.alpha,
        },
    ))
}

/// Draw and cache a seamless 1-cell-wide supersampled sinusoidal curly underline
/// mask (SGR `4:3`). Adjacent cells connect continuously with constant stroke
/// thickness and zero per-frame heap allocation once cached.
pub fn curly_underline_glyph(metrics: CellMetrics, atlas: &mut GlyphAtlas) -> CachedGlyph {
    let cw = metrics.width_px.round().clamp(1.0, 255.0) as u16;
    let ch = metrics.height_px.round().clamp(1.0, 255.0) as u16;
    let key = GlyphKey {
        engine_id: (cw << 8) | ch,
        font_idx: BUILTIN_DECOR_FONT_IDX,
        glyph_id: 1,
        size_q: (metrics.font_size_px * 4.0).round().clamp(16.0, 65000.0) as u16,
        synthetic_bold: false,
    };
    if let Some(cached) = atlas.get(&key) {
        return cached;
    }

    let mut canvas = Canvas::new(metrics);
    canvas.curly_underline(metrics);
    // Crop vertically to the inked band so the wave uses minimal atlas space.
    let mut y_min = canvas.h;
    let mut y_max = 0u32;
    for y in 0..canvas.h {
        let row_start = (y * canvas.w) as usize;
        if canvas.alpha[row_start..row_start + canvas.w as usize]
            .iter()
            .any(|&a| a != 0)
        {
            y_min = y_min.min(y);
            y_max = y_max.max(y + 1);
        }
    }
    if y_min >= y_max {
        return CachedGlyph::empty();
    }
    let slice = &canvas.alpha[(y_min * canvas.w) as usize..(y_max * canvas.w) as usize];
    atlas.insert(
        key,
        GlyphBitmap {
            kind: AtlasKind::Mask,
            left: 0,
            top: metrics.baseline_px.round() as i32 - y_min as i32,
            width: canvas.w,
            height: y_max - y_min,
            pixels: slice,
        },
    )
}

/// One cell's worth of 8-bit coverage, plus the stroke widths every shape in it
/// is built from.
struct Canvas {
    w: u32,
    h: u32,
    alpha: Vec<u8>,
    fw: f32,
    fh: f32,
    light: f32,
    heavy: f32,
}

impl Canvas {
    fn new(metrics: CellMetrics) -> Self {
        let w = metrics.width_px.round().max(1.0) as u32;
        let h = metrics.height_px.round().max(1.0) as u32;
        let (fw, fh) = (w as f32, h as f32);
        let light = metrics
            .underline_thickness_px
            .round()
            .clamp(1.0, (fw / 4.0).floor().max(1.0));
        let heavy = (light * 2.0).min((fw / 2.0).floor().max(light));
        Self {
            w,
            h,
            alpha: vec![0u8; (w * h) as usize],
            fw,
            fh,
            light,
            heavy,
        }
    }

    fn draw(&mut self, cp: u32) {
        match cp {
            0x2504..=0x250B | 0x254C..=0x254F => self.dashed(cp),
            0x256D..=0x2570 => self.arc(cp),
            0x2571..=0x2573 => self.diagonal(cp),
            0x2580..=0x259F => self.block(cp),
            0x2800..=0x28FF => self.braille(cp),
            0xE0B0..=0xE0BF => self.powerline(cp),
            0x1FB00..=0x1FB3B => self.sextant(cp),
            _ => self.arms(ARMS[(cp - 0x2500) as usize]),
        }
    }

    // --- primitives ---------------------------------------------------------

    #[inline]
    fn ink(&mut self, px: u32, py: u32, cover: u8, add: bool) {
        let i = (py * self.w + px) as usize;
        self.alpha[i] = if add {
            self.alpha[i].max(cover)
        } else {
            self.alpha[i].saturating_sub(cover)
        };
    }

    /// Combine an axis-aligned rectangle with what is already drawn, using the
    /// exact area each pixel shares with it.
    fn fill(&mut self, x0: f32, y0: f32, x1: f32, y1: f32, add: bool) {
        let (x0, y0) = (x0.max(0.0), y0.max(0.0));
        let (x1, y1) = (x1.min(self.fw), y1.min(self.fh));
        if x1 <= x0 || y1 <= y0 {
            return;
        }
        for py in (y0 as u32)..(y1.ceil() as u32).min(self.h) {
            let cy = (y1.min(py as f32 + 1.0) - y0.max(py as f32)).max(0.0);
            for px in (x0 as u32)..(x1.ceil() as u32).min(self.w) {
                let cx = (x1.min(px as f32 + 1.0) - x0.max(px as f32)).max(0.0);
                self.ink(px, py, (cx * cy * 255.0).round() as u8, add);
            }
        }
    }

    fn rect(&mut self, x0: f32, y0: f32, x1: f32, y1: f32) {
        self.fill(x0, y0, x1, y1, true);
    }

    /// Take a rectangle back out: the gap between a double line's two strokes.
    fn erase(&mut self, x0: f32, y0: f32, x1: f32, y1: f32) {
        self.fill(x0, y0, x1, y1, false);
    }

    /// Add a shape given as a point test, antialiased by supersampling.
    fn shape(&mut self, inside: impl Fn(f32, f32) -> bool) {
        let step = 1.0 / SUPERSAMPLE as f32;
        for py in 0..self.h {
            for px in 0..self.w {
                let mut hits = 0u32;
                for sy in 0..SUPERSAMPLE {
                    let y = py as f32 + (sy as f32 + 0.5) * step;
                    for sx in 0..SUPERSAMPLE {
                        let x = px as f32 + (sx as f32 + 0.5) * step;
                        hits += u32::from(inside(x, y));
                    }
                }
                if hits > 0 {
                    let cover = (hits * 255) / (SUPERSAMPLE * SUPERSAMPLE);
                    self.ink(px, py, cover as u8, true);
                }
            }
        }
    }

    #[inline]
    fn thickness(&self, weight: u8) -> f32 {
        match weight {
            L => self.light,
            H => self.heavy,
            D => self.light * 3.0,
            _ => 0.0,
        }
    }

    /// A stroke of thickness `t` centred on `center` and snapped to whole pixels.
    /// A zero thickness collapses to the centre, where an arm with no partner
    /// stops.
    #[inline]
    fn band(&self, center: f32, t: f32) -> (f32, f32) {
        if t <= 0.0 {
            return (center.round(), center.round());
        }
        let lo = (center - t * 0.5).round();
        (lo, lo + t)
    }

    // --- box drawing --------------------------------------------------------

    /// Where arm `i` (up, right, down, left) lies: its own thickness across, and
    /// from the cell edge to the far side of the band its perpendicular arms
    /// occupy, so corners and tees close.
    fn arm_rect(&self, i: usize, t: f32, vx: (f32, f32), hy: (f32, f32)) -> (f32, f32, f32, f32) {
        let (cx, cy) = (self.fw * 0.5, self.fh * 0.5);
        match i {
            0 => {
                let (x0, x1) = self.band(cx, t);
                (x0, 0.0, x1, hy.1)
            }
            1 => {
                let (y0, y1) = self.band(cy, t);
                (vx.0, y0, self.fw, y1)
            }
            2 => {
                let (x0, x1) = self.band(cx, t);
                (x0, hy.0, x1, self.fh)
            }
            _ => {
                let (y0, y1) = self.band(cy, t);
                (0.0, y0, vx.1, y1)
            }
        }
    }

    /// The gap between the two strokes of double arm `i`. It reaches one light
    /// stroke past the centre, which is what breaks the near stroke of a crossing
    /// double line while leaving the far one whole (`╠`, `╦`).
    fn gap_rect(&self, i: usize, gx: (f32, f32), gy: (f32, f32)) -> (f32, f32, f32, f32) {
        match i {
            0 => (gx.0, 0.0, gx.1, gy.1),
            1 => (gx.0, gy.0, self.fw, gy.1),
            2 => (gx.0, gy.0, gx.1, self.fh),
            _ => (0.0, gy.0, gx.1, gy.1),
        }
    }

    /// Draw the four arms packed in `packed`.
    ///
    /// Double arms go down first as one solid band three light strokes wide, then
    /// the gap between their strokes is carved out, then the light and heavy arms
    /// are drawn over the result. Drawing the single strokes last is what keeps a
    /// light line crossing a double one unbroken (`╪`, `╫`).
    fn arms(&mut self, packed: u8) {
        let w = [
            packed & 3,
            (packed >> 2) & 3,
            (packed >> 4) & 3,
            packed >> 6,
        ];
        let (cx, cy) = (self.fw * 0.5, self.fh * 0.5);
        let vx = self.band(cx, self.thickness(w[0].max(w[2])));
        let hy = self.band(cy, self.thickness(w[1].max(w[3])));
        let gx = self.band(cx, self.light);
        let gy = self.band(cy, self.light);

        for (i, &weight) in w.iter().enumerate() {
            if weight == D {
                let r = self.arm_rect(i, self.thickness(D), vx, hy);
                self.rect(r.0, r.1, r.2, r.3);
            }
        }
        for (i, &weight) in w.iter().enumerate() {
            if weight == D {
                let r = self.gap_rect(i, gx, gy);
                self.erase(r.0, r.1, r.2, r.3);
            }
        }
        for (i, &weight) in w.iter().enumerate() {
            if weight == L || weight == H {
                let r = self.arm_rect(i, self.thickness(weight), vx, hy);
                self.rect(r.0, r.1, r.2, r.3);
            }
        }
    }

    /// A straight line broken into dashes: `n` evenly spaced marks each filling
    /// seven tenths of its pitch.
    fn dashed(&mut self, cp: u32) {
        let packed = ARMS[(cp - 0x2500) as usize];
        let vertical = (packed & 3) != 0;
        let weight = if vertical {
            packed & 3
        } else {
            (packed >> 2) & 3
        };
        let n = match cp {
            0x2504..=0x2507 => 3.0,
            0x2508..=0x250B => 4.0,
            _ => 2.0,
        };
        let (len, cross) = if vertical {
            (self.fh, self.fw)
        } else {
            (self.fw, self.fh)
        };
        let (b0, b1) = self.band(cross * 0.5, self.thickness(weight));
        for i in 0..n as u32 {
            let s = (len * i as f32 / n).round();
            let e = (len * (i as f32 + 0.7) / n).round();
            if vertical {
                self.rect(b0, s, b1, e);
            } else {
                self.rect(s, b0, e, b1);
            }
        }
    }

    /// A rounded corner: a quarter circle of the largest radius that still fits
    /// between the cell's centre and the two edges the arms leave by, with a
    /// straight stub from each end of it to the edge.
    fn arc(&mut self, cp: u32) {
        let (hdir, vdir) = match cp {
            0x256D => (1.0f32, 1.0f32),
            0x256E => (-1.0, 1.0),
            0x256F => (-1.0, -1.0),
            _ => (1.0, -1.0),
        };
        let (cx, cy) = (self.fw * 0.5, self.fh * 0.5);
        let r = (if hdir > 0.0 { self.fw - cx } else { cx }).min(if vdir > 0.0 {
            self.fh - cy
        } else {
            cy
        });
        let (ax, ay) = (cx + hdir * r, cy + vdir * r);
        let half = self.light * 0.5;
        self.shape(|x, y| {
            (x - ax) * hdir <= 0.0
                && (y - ay) * vdir <= 0.0
                && (((x - ax).powi(2) + (y - ay).powi(2)).sqrt() - r).abs() <= half
        });

        let (b0, b1) = self.band(cy, self.light);
        if hdir > 0.0 {
            self.rect(ax, b0, self.fw, b1);
        } else {
            self.rect(0.0, b0, ax, b1);
        }
        let (b0, b1) = self.band(cx, self.light);
        if vdir > 0.0 {
            self.rect(b0, ay, b1, self.fh);
        } else {
            self.rect(b0, 0.0, b1, ay);
        }
    }

    /// `╱`, `╲` and the cross of both, as corner-to-corner strokes.
    fn diagonal(&mut self, cp: u32) {
        let (w, h) = (self.fw, self.fh);
        let reach = self.light * 0.5 * (w * w + h * h).sqrt();
        let falling = cp != 0x2571;
        let rising = cp != 0x2572;
        self.shape(|x, y| {
            (falling && (x * h - y * w).abs() <= reach)
                || (rising && (x * h + y * w - w * h).abs() <= reach)
        });
    }

    // --- block elements -----------------------------------------------------

    /// Half, eighth and quadrant blocks, and the three shades.
    ///
    /// Every edge is snapped to a whole pixel, so a block and its complement
    /// (`▀` and `▄`, `▌` and `▐`) cover the cell exactly once between them. The
    /// shades are drawn as flat coverage rather than a stipple, which keeps them
    /// even at any cell size.
    fn block(&mut self, cp: u32) {
        let (w, h) = (self.fw, self.fh);
        match cp {
            0x2580 => self.rect(0.0, 0.0, w, (h * 0.5).round()),
            0x2581..=0x2587 => {
                let f = (cp - 0x2580) as f32 / 8.0;
                self.rect(0.0, (h * (1.0 - f)).round(), w, h);
            }
            0x2588 => self.rect(0.0, 0.0, w, h),
            0x2589..=0x258F => {
                let f = (0x2590 - cp) as f32 / 8.0;
                self.rect(0.0, 0.0, (w * f).round(), h);
            }
            0x2590 => self.rect((w * 0.5).round(), 0.0, w, h),
            0x2591..=0x2593 => {
                let shade = (255 * (cp - 0x2590) / 4) as u8;
                self.alpha.fill(shade);
            }
            0x2594 => self.rect(0.0, 0.0, w, (h / 8.0).round()),
            0x2595 => self.rect((w * 7.0 / 8.0).round(), 0.0, w, h),
            _ => {
                let mask = QUADRANTS[(cp - 0x2596) as usize];
                let (cx, cy) = ((w * 0.5).round(), (h * 0.5).round());
                if mask & 1 != 0 {
                    self.rect(0.0, 0.0, cx, cy);
                }
                if mask & 2 != 0 {
                    self.rect(cx, 0.0, w, cy);
                }
                if mask & 4 != 0 {
                    self.rect(0.0, cy, cx, h);
                }
                if mask & 8 != 0 {
                    self.rect(cx, cy, w, h);
                }
            }
        }
    }

    // --- Braille Patterns (U+2800..=U+28FF) ---------------------------------

    /// Exact 2x4 Braille dot grid centered symmetrically in the cell.
    /// Bit mapping per Unicode: left column rows 0..3 = bits 0,1,2,6;
    /// right column rows 0..3 = bits 3,4,5,7.
    fn braille(&mut self, cp: u32) {
        let bits = (cp - 0x2800) as u8;
        if bits == 0 {
            return;
        }
        let (w, h) = (self.fw, self.fh);
        let col_x = [w * 0.25, w * 0.75];
        let row_y = [h * 0.125, h * 0.375, h * 0.625, h * 0.875];
        let radius = (w * 0.165).min(h * 0.085).max(0.85);
        let r2 = radius * radius;
        const DOT_MAP: [(u8, usize, usize); 8] = [
            (0, 0, 0),
            (1, 0, 1),
            (2, 0, 2),
            (6, 0, 3),
            (3, 1, 0),
            (4, 1, 1),
            (5, 1, 2),
            (7, 1, 3),
        ];
        self.shape(|x, y| {
            for &(bit, c, r) in &DOT_MAP {
                if (bits & (1u8 << bit)) != 0 {
                    let dx = x - col_x[c];
                    let dy = y - row_y[r];
                    if dx * dx + dy * dy <= r2 {
                        return true;
                    }
                }
            }
            false
        });
    }

    // --- Legacy Computing Sextants (U+1FB00..=U+1FB3B) ----------------------

    /// Pixel-snapped 2x3 cell mosaic covering all 60 non-block sextant patterns.
    fn sextant(&mut self, cp: u32) {
        let idx = cp - 0x1FB00;
        // Skip masks 0 (space), 21 (left half), 42 (right half), 63 (full block).
        let mask = if idx < 20 {
            idx + 1
        } else if idx < 40 {
            idx + 2
        } else {
            idx + 3
        };
        let (w, h) = (self.fw, self.fh);
        let xs = [0.0, (w * 0.5).round(), w];
        let ys = [0.0, (h / 3.0).round(), (h * 2.0 / 3.0).round(), h];
        for row in 0..3usize {
            for col in 0..2usize {
                let bit = row * 2 + col;
                if (mask & (1 << bit)) != 0 {
                    self.rect(xs[col], ys[row], xs[col + 1], ys[row + 1]);
                }
            }
        }
    }

    // --- Smooth curly underline (SGR 4:3) -----------------------------------

    /// Seamless 1-cell sinusoidal wave with slope-compensated constant thickness.
    fn curly_underline(&mut self, metrics: CellMetrics) {
        let (w, h) = (self.fw, self.fh);
        let t = metrics.underline_thickness_px.max(1.0);
        let half_t = (t * 0.55).max(0.65);
        let avail_below = (h - metrics.baseline_px).max(t * 2.0);
        let amp = (t * 0.85).clamp(1.25, (avail_below * 0.34).max(1.25));
        let cy = metrics
            .underline_pos_px
            .clamp(metrics.baseline_px + amp + half_t * 0.5, h - amp - half_t)
            .clamp(amp + half_t, (h - amp - half_t).max(amp + half_t));
        let k = std::f32::consts::TAU / w;
        self.shape(|x, y| {
            let phase = k * x;
            let curve_y = cy + amp * phase.sin();
            let slope = amp * k * phase.cos();
            let perp = (y - curve_y).abs() / (1.0 + slope * slope).sqrt();
            perp <= half_t
        });
    }

    // --- Powerline & Powerline Extra (U+E0B0..=U+E0BF) ----------------------

    /// The separator triangles, chevrons, half circles, and corner diagonals of
    /// `U+E0B0..=U+E0BF`, each filling the cell edge to edge so runs leave no seam.
    fn powerline(&mut self, cp: u32) {
        let (w, h) = (self.fw, self.fh);
        let cy = h * 0.5;
        let half = self.light * 0.5;
        let outer = |x: f32, y: f32, rx: f32, ry: f32| (x / rx).powi(2) + ((y - cy) / ry).powi(2);
        let (ix, iy) = ((w - self.light).max(0.5), (cy - self.light).max(0.5));
        match cp {
            0xE0B0 => self.shape(|x, y| x * cy <= w * (cy - (y - cy).abs())),
            0xE0B2 => self.shape(|x, y| (w - x) * cy <= w * (cy - (y - cy).abs())),
            0xE0B1 => self.shape(|x, y| {
                seg_dist(x, y, 0.0, 0.0, w, cy).min(seg_dist(x, y, w, cy, 0.0, h)) <= half
            }),
            0xE0B3 => self.shape(|x, y| {
                seg_dist(x, y, w, 0.0, 0.0, cy).min(seg_dist(x, y, 0.0, cy, w, h)) <= half
            }),
            0xE0B4 => self.shape(|x, y| outer(x, y, w, cy) <= 1.0),
            0xE0B6 => self.shape(|x, y| outer(w - x, y, w, cy) <= 1.0),
            0xE0B5 => {
                self.shape(|x, y| outer(x, y, w, cy) <= 1.0 && outer(x, y, ix, iy) > 1.0);
            }
            0xE0B7 => {
                self.shape(|x, y| outer(w - x, y, w, cy) <= 1.0 && outer(w - x, y, ix, iy) > 1.0);
            }
            // Powerline Extra corner triangles & diagonal hairlines:
            0xE0B8 => self.shape(|x, y| y * w >= x * h),
            0xE0BA => self.shape(|x, y| y * w >= (w - x) * h),
            0xE0BC => self.shape(|x, y| (h - y) * w >= x * h),
            0xE0BE => self.shape(|x, y| (h - y) * w >= (w - x) * h),
            0xE0B9 | 0xE0BF => self.shape(|x, y| seg_dist(x, y, 0.0, 0.0, w, h) <= half),
            _ => self.shape(|x, y| seg_dist(x, y, w, 0.0, 0.0, h) <= half),
        }
    }
}

/// Distance from `(px, py)` to the segment `(ax, ay)`..`(bx, by)`.
fn seg_dist(px: f32, py: f32, ax: f32, ay: f32, bx: f32, by: f32) -> f32 {
    let (dx, dy) = (bx - ax, by - ay);
    let t = (((px - ax) * dx + (py - ay) * dy) / (dx * dx + dy * dy)).clamp(0.0, 1.0);
    ((px - ax - t * dx).powi(2) + (py - ay - t * dy).powi(2)).sqrt()
}

/// Pack the four arms of a box-drawing character, two bits each.
const fn arms(up: u8, right: u8, down: u8, left: u8) -> u8 {
    up | (right << 2) | (down << 4) | (left << 6)
}

/// The arms of every character in U+2500..=U+257F, in order.
///
/// The dashed characters take the orientation and weight of their line from here
/// and break it up themselves; the arcs and diagonals are drawn from their
/// codepoint alone, so their entries are zero.
#[rustfmt::skip]
const ARMS: [u8; 128] = [
    /* ─ ━ │ ┃ */ arms(N,L,N,L), arms(N,H,N,H), arms(L,N,L,N), arms(H,N,H,N),
    /* ┄ ┅ ┆ ┇ */ arms(N,L,N,L), arms(N,H,N,H), arms(L,N,L,N), arms(H,N,H,N),
    /* ┈ ┉ ┊ ┋ */ arms(N,L,N,L), arms(N,H,N,H), arms(L,N,L,N), arms(H,N,H,N),
    /* ┌ ┍ ┎ ┏ */ arms(N,L,L,N), arms(N,H,L,N), arms(N,L,H,N), arms(N,H,H,N),
    /* ┐ ┑ ┒ ┓ */ arms(N,N,L,L), arms(N,N,L,H), arms(N,N,H,L), arms(N,N,H,H),
    /* └ ┕ ┖ ┗ */ arms(L,L,N,N), arms(L,H,N,N), arms(H,L,N,N), arms(H,H,N,N),
    /* ┘ ┙ ┚ ┛ */ arms(L,N,N,L), arms(L,N,N,H), arms(H,N,N,L), arms(H,N,N,H),
    /* ├ ┝ ┞ ┟ */ arms(L,L,L,N), arms(L,H,L,N), arms(H,L,L,N), arms(L,L,H,N),
    /* ┠ ┡ ┢ ┣ */ arms(H,L,H,N), arms(H,H,L,N), arms(L,H,H,N), arms(H,H,H,N),
    /* ┤ ┥ ┦ ┧ */ arms(L,N,L,L), arms(L,N,L,H), arms(H,N,L,L), arms(L,N,H,L),
    /* ┨ ┩ ┪ ┫ */ arms(H,N,H,L), arms(H,N,L,H), arms(L,N,H,H), arms(H,N,H,H),
    /* ┬ ┭ ┮ ┯ */ arms(N,L,L,L), arms(N,L,L,H), arms(N,H,L,L), arms(N,H,L,H),
    /* ┰ ┱ ┲ ┳ */ arms(N,L,H,L), arms(N,L,H,H), arms(N,H,H,L), arms(N,H,H,H),
    /* ┴ ┵ ┶ ┷ */ arms(L,L,N,L), arms(L,L,N,H), arms(L,H,N,L), arms(L,H,N,H),
    /* ┸ ┹ ┺ ┻ */ arms(H,L,N,L), arms(H,L,N,H), arms(H,H,N,L), arms(H,H,N,H),
    /* ┼ ┽ ┾ ┿ */ arms(L,L,L,L), arms(L,L,L,H), arms(L,H,L,L), arms(L,H,L,H),
    /* ╀ ╁ ╂ ╃ */ arms(H,L,L,L), arms(L,L,H,L), arms(H,L,H,L), arms(H,L,L,H),
    /* ╄ ╅ ╆ ╇ */ arms(H,H,L,L), arms(L,L,H,H), arms(L,H,H,L), arms(H,H,L,H),
    /* ╈ ╉ ╊ ╋ */ arms(L,H,H,H), arms(H,L,H,H), arms(H,H,H,L), arms(H,H,H,H),
    /* ╌ ╍ ╎ ╏ */ arms(N,L,N,L), arms(N,H,N,H), arms(L,N,L,N), arms(H,N,H,N),
    /* ═ ║ ╒ ╓ */ arms(N,D,N,D), arms(D,N,D,N), arms(N,D,L,N), arms(N,L,D,N),
    /* ╔ ╕ ╖ ╗ */ arms(N,D,D,N), arms(N,N,L,D), arms(N,N,D,L), arms(N,N,D,D),
    /* ╘ ╙ ╚ ╛ */ arms(L,D,N,N), arms(D,L,N,N), arms(D,D,N,N), arms(L,N,N,D),
    /* ╜ ╝ ╞ ╟ */ arms(D,N,N,L), arms(D,N,N,D), arms(L,D,L,N), arms(D,L,D,N),
    /* ╠ ╡ ╢ ╣ */ arms(D,D,D,N), arms(L,N,L,D), arms(D,N,D,L), arms(D,N,D,D),
    /* ╤ ╥ ╦ ╧ */ arms(N,D,L,D), arms(N,L,D,L), arms(N,D,D,D), arms(L,D,N,D),
    /* ╨ ╩ ╪ ╫ */ arms(D,L,N,L), arms(D,D,N,D), arms(L,D,L,D), arms(D,L,D,L),
    /* ╬ ╭ ╮ ╯ */ arms(D,D,D,D), 0, 0, 0,
    /* ╰ ╱ ╲ ╳ */ 0, 0, 0, 0,
    /* ╴ ╵ ╶ ╷ */ arms(N,N,N,L), arms(L,N,N,N), arms(N,L,N,N), arms(N,N,L,N),
    /* ╸ ╹ ╺ ╻ */ arms(N,N,N,H), arms(H,N,N,N), arms(N,H,N,N), arms(N,N,H,N),
    /* ╼ ╽ ╾ ╿ */ arms(N,H,N,L), arms(L,N,H,N), arms(N,L,N,H), arms(H,N,L,N),
];

/// Which quadrants U+2596..=U+259F fill: bit 0 upper left, bit 1 upper right,
/// bit 2 lower left, bit 3 lower right.
const QUADRANTS: [u8; 10] = [
    0b0100, 0b1000, 0b0001, 0b1101, 0b1001, 0b0111, 0b1011, 0b0010, 0b0110, 0b1110,
];

#[cfg(test)]
mod tests {
    use super::*;

    fn metrics() -> CellMetrics {
        CellMetrics::fallback(13.0, 2.0)
    }

    fn draw(cp: u32) -> Canvas {
        let mut canvas = Canvas::new(metrics());
        canvas.draw(cp);
        canvas
    }

    #[test]
    fn full_block_covers_every_pixel() {
        let block = draw(0x2588);
        assert!(block.alpha.iter().all(|&a| a == 255));
    }

    #[test]
    fn half_blocks_tile_into_the_full_block() {
        for (a, b) in [(0x2580, 0x2584), (0x258C, 0x2590)] {
            let (a, b) = (draw(a), draw(b));
            for (x, y) in a.alpha.iter().zip(&b.alpha) {
                assert_eq!(
                    u32::from(*x) + u32::from(*y),
                    255,
                    "the two halves overlap or leave a gap"
                );
            }
        }
    }

    #[test]
    fn lines_run_edge_to_edge() {
        let h = draw(0x2500);
        assert!(
            (0..h.w).all(|x| (0..h.h).any(|y| h.alpha[(y * h.w + x) as usize] == 255)),
            "the horizontal line has a gap"
        );
        let v = draw(0x2502);
        assert!(
            (0..v.h).all(|y| (0..v.w).any(|x| v.alpha[(y * v.w + x) as usize] == 255)),
            "the vertical line has a gap"
        );
    }

    #[test]
    fn covers_only_its_own_characters() {
        let mut atlas = GlyphAtlas::new();
        assert!(builtin_glyph(u32::from('A'), metrics(), &mut atlas).is_none());
        assert!(builtin_glyph(0x24FF, metrics(), &mut atlas).is_none());
        assert!(builtin_glyph(0x25A0, metrics(), &mut atlas).is_none());
        assert!(builtin_glyph(0xE0AF, metrics(), &mut atlas).is_none());
        assert!(builtin_glyph(0x2500, metrics(), &mut atlas).is_some());
        assert!(builtin_glyph(0x28FF, metrics(), &mut atlas).is_some());
        assert!(builtin_glyph(0xE0BF, metrics(), &mut atlas).is_some());
        assert!(builtin_glyph(0x1FB00, metrics(), &mut atlas).is_some());
        assert!(builtin_glyph(0x1FB3B, metrics(), &mut atlas).is_some());
        assert!(builtin_glyph(0x1FB3C, metrics(), &mut atlas).is_none());
    }

    #[test]
    fn sextant_complements_tile_into_full_block() {
        for i in 0..30u32 {
            let a = draw(0x1FB00 + i);
            let b = draw(0x1FB00 + (59 - i));
            for (x, y) in a.alpha.iter().zip(&b.alpha) {
                assert_eq!(
                    u32::from(*x) + u32::from(*y),
                    255,
                    "sextants U+{:04X} and U+{:04X} overlap or leave a gap",
                    0x1FB00 + i,
                    0x1FB00 + (59 - i)
                );
            }
        }
    }

    #[test]
    fn braille_dots_are_horizontally_symmetric_and_curly_is_cached() {
        let tl = draw(0x2801);
        let tr = draw(0x2808);
        for y in 0..tl.h {
            for x in 0..tl.w {
                assert_eq!(
                    tl.alpha[(y * tl.w + x) as usize],
                    tr.alpha[(y * tr.w + (tl.w - 1 - x)) as usize]
                );
            }
        }
        let mut atlas = GlyphAtlas::new();
        let c1 = curly_underline_glyph(metrics(), &mut atlas);
        let c2 = curly_underline_glyph(metrics(), &mut atlas);
        assert_eq!(c1, c2);
        assert!(c1.width > 0 && c1.height > 0);
        assert_eq!(atlas.len(), 1);
    }

    #[test]
    fn caches_one_atlas_entry_per_codepoint() {
        let mut atlas = GlyphAtlas::new();
        let first = builtin_glyph(0x2588, metrics(), &mut atlas).expect("drawn");
        let again = builtin_glyph(0x2588, metrics(), &mut atlas).expect("cached");
        assert_eq!(first, again);
        assert_eq!(atlas.len(), 1);
    }
}
