//! Scene builder converting `nd7term::RenderState` into instanced GPU primitives.
//!
//! Emits two flat instance buffers per frame:
//! - [`RectInstance`]: cell backgrounds (run-merged), selection overlays,
//!   underlines/strikethrough/overline, and cursor geometry.
//! - [`GlyphInstance`]: monochrome mask and color emoji glyph quads referencing
//!   [`GlyphAtlas`].

use bytemuck::{Pod, Zeroable};
use nd7term::grid::{CellWide, StyleColor, style_flags};
use nd7term::render::RenderCursorStyle;
use nd7term::{RenderState, Rgb};

use crate::atlas::{AtlasKind, CachedGlyph, GlyphAtlas};
use crate::font::{CellMetrics, FontEngine, FontStyle};

/// Selection highlight overlay tint (linear RGBA, translucent blue).
const SELECTION_BG: [f32; 4] = [0.12, 0.28, 0.68, 0.42];

/// Where the cursor is drawn: its cell in the viewport and that cell's pixel rect.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct CursorCell {
    /// Visual column the cursor is drawn at.
    pub col: u16,
    /// Viewport row, counted from the top of the viewport.
    pub row: u16,
    pub x_px: f32,
    pub y_px: f32,
    /// Cell width, doubled when the cursor sits on a wide character.
    pub width_px: f32,
    pub height_px: f32,
}

/// Locate the cell the cursor is drawn in, or `None` when the cursor is outside the viewport.
///
/// DECTCEM visibility is ignored: a hidden cursor still has a position. [`Scene::build`] uses
/// this for the cursor rects it pushes, so the drawn cursor and any reported one agree. Once
/// lines are reordered for display (UAX #9), this is where the logical column becomes a visual
/// one.
pub fn cursor_cell(
    state: &RenderState,
    metrics: CellMetrics,
    padding: (f32, f32),
) -> Option<CursorCell> {
    let cv = state.cursor().viewport?;
    let overscan_above = usize::from(state.overscan().above);
    let all_rows = state.row_data();
    let vp_rows = usize::from(state.rows());
    let rows = all_rows.get(overscan_above..(overscan_above + vp_rows).min(all_rows.len()))?;

    let row = usize::from(cv.y);
    let col = usize::from(cv.x);
    if row >= rows.len() || col >= usize::from(state.cols()) {
        return None;
    }
    let wide = rows[row]
        .raws
        .get(col)
        .is_some_and(|c| c.wide() == CellWide::Wide);
    Some(CursorCell {
        col: cv.x,
        row: cv.y,
        x_px: padding.0 + (col as f32) * metrics.width_px,
        y_px: padding.1 + (row as f32) * metrics.height_px,
        width_px: metrics.width_px * if wide { 2.0 } else { 1.0 },
        height_px: metrics.height_px,
    })
}

/// GPU instance for Pass 1 (colored rectangles).
#[repr(C)]
#[derive(Debug, Clone, Copy, Pod, Zeroable)]
pub struct RectInstance {
    pub pos: [f32; 2],
    pub size: [f32; 2],
    pub color: [f32; 4],
}

/// GPU instance for Pass 2 (textured glyphs).
#[repr(C)]
#[derive(Debug, Clone, Copy, Pod, Zeroable)]
pub struct GlyphInstance {
    pub pos: [f32; 2],
    pub size: [f32; 2],
    pub uv_min: [f32; 2],
    pub uv_max: [f32; 2],
    pub color: [f32; 4],
    pub kind: u32,
    pub _pad: [u32; 3],
}

/// Reusable CPU-side scene buffers ready for upload to `wgpu`.
#[derive(Default)]
pub struct Scene {
    pub clear_color: [f64; 4],
    pub rects: Vec<RectInstance>,
    pub glyphs: Vec<GlyphInstance>,
    /// Reusable scratch buffer for assembling multi-codepoint grapheme clusters.
    cluster_buf: String,
}

impl Scene {
    pub fn new() -> Self {
        Self {
            clear_color: [0.0, 0.0, 0.0, 1.0],
            rects: Vec::with_capacity(256),
            glyphs: Vec::with_capacity(2048),
            cluster_buf: String::with_capacity(32),
        }
    }

    /// Rebuild `rects` and `glyphs` from `state` using `fonts` and `atlas`.
    pub fn build(
        &mut self,
        state: &RenderState,
        fonts: &mut FontEngine,
        atlas: &mut GlyphAtlas,
        focused: bool,
        padding: (f32, f32),
    ) {
        self.rects.clear();
        self.glyphs.clear();

        let colors = state.colors();
        let default_bg = colors.background;
        let default_fg = colors.foreground;
        let clear = rgb_to_linear(default_bg, 1.0);
        self.clear_color = [
            f64::from(clear[0]),
            f64::from(clear[1]),
            f64::from(clear[2]),
            1.0,
        ];

        let metrics = fonts.metrics();
        let cw = metrics.width_px;
        let ch = metrics.height_px;
        let (pad_x, pad_y) = padding;

        let overscan_above = usize::from(state.overscan().above);
        let vp_rows = usize::from(state.rows());
        let vp_cols = usize::from(state.cols());
        let all_rows = state.row_data();
        if overscan_above >= all_rows.len() {
            return;
        }
        let rows = &all_rows[overscan_above..(overscan_above + vp_rows).min(all_rows.len())];

        let cursor = state.cursor();
        let cursor_vp = if cursor.visible {
            cursor.viewport
        } else {
            None
        };
        let effective_cursor_style = if !focused && cursor.visual_style == RenderCursorStyle::Block
        {
            RenderCursorStyle::BlockHollow
        } else {
            cursor.visual_style
        };
        let cursor_rgb = colors.cursor.unwrap_or(default_fg);

        for (y, row) in rows.iter().enumerate() {
            let row_y = pad_y + (y as f32) * ch;
            let cols = vp_cols.min(row.raws.len());

            // 1. Run-merged non-default cell backgrounds.
            let mut run_start: Option<usize> = None;
            let mut run_rgb = default_bg;
            for x in 0..cols {
                let cell = row.raws[x];
                let style = if cell.style_id() != 0 {
                    row.styles.get(x).copied().unwrap_or_default()
                } else {
                    Default::default()
                };
                let inverse = (style.flags & style_flags::INVERSE) != 0;
                let mut bg = row.cell_bg_rgb(x, &colors.palette).unwrap_or(default_bg);
                if inverse {
                    bg = row.cell_fg_rgb(x, &colors.palette).unwrap_or(default_fg);
                }

                if bg != default_bg {
                    match run_start {
                        Some(_) if run_rgb == bg => {}
                        Some(start) => {
                            self.push_rect(
                                pad_x + (start as f32) * cw,
                                row_y,
                                ((x - start) as f32) * cw,
                                ch,
                                rgb_to_linear(run_rgb, 1.0),
                            );
                            run_start = Some(x);
                            run_rgb = bg;
                        }
                        None => {
                            run_start = Some(x);
                            run_rgb = bg;
                        }
                    }
                } else if let Some(start) = run_start.take() {
                    self.push_rect(
                        pad_x + (start as f32) * cw,
                        row_y,
                        ((x - start) as f32) * cw,
                        ch,
                        rgb_to_linear(run_rgb, 1.0),
                    );
                }
            }
            if let Some(start) = run_start {
                self.push_rect(
                    pad_x + (start as f32) * cw,
                    row_y,
                    ((cols - start) as f32) * cw,
                    ch,
                    rgb_to_linear(run_rgb, 1.0),
                );
            }

            // 2. Selection highlight for this row.
            if let Some((sel_start, sel_end)) = row.selection {
                let s = usize::from(sel_start).min(cols);
                let e = (usize::from(sel_end) + 1).min(cols);
                if s < e {
                    self.push_rect(
                        pad_x + (s as f32) * cw,
                        row_y,
                        ((e - s) as f32) * cw,
                        ch,
                        SELECTION_BG,
                    );
                }
            }

            // 3. Cells: decorations + glyphs.
            let mask_size = atlas.mask_atlas().size();
            let color_size = atlas.color_atlas().size();
            // Note: atlas may grow mid-loop, so we compute UVs using the current atlas size
            // in a second tiny pass or store atlas pixel coords? Better: compute UVs after
            // rasterization in a final fixup if atlas grew, OR read atlas size per push and
            // recompute only if size changed! Let's track initial sizes and fixup on growth.
            let _ = (mask_size, color_size);

            for x in 0..cols {
                let cell = row.raws[x];
                let wide = cell.wide();
                if matches!(wide, CellWide::SpacerTail | CellWide::SpacerHead) {
                    continue;
                }
                let cell_span = if wide == CellWide::Wide { 2.0 } else { 1.0 };
                let cell_x = pad_x + (x as f32) * cw;

                let style = if cell.style_id() != 0 {
                    row.styles.get(x).copied().unwrap_or_default()
                } else {
                    Default::default()
                };
                let flags = style.flags;
                let inverse = (flags & style_flags::INVERSE) != 0;
                let faint = (flags & style_flags::FAINT) != 0;
                let invisible = (flags & style_flags::INVISIBLE) != 0;

                let mut fg_rgb = row.cell_fg_rgb(x, &colors.palette).unwrap_or(default_fg);
                let bg_rgb = row.cell_bg_rgb(x, &colors.palette).unwrap_or(default_bg);
                if inverse {
                    fg_rgb = bg_rgb;
                }

                // If solid block cursor sits on this cell, contrast glyph with default bg.
                let on_block_cursor = effective_cursor_style == RenderCursorStyle::Block
                    && cursor_vp.is_some_and(|cv| usize::from(cv.y) == y && usize::from(cv.x) == x);
                if on_block_cursor {
                    fg_rgb = default_bg;
                }

                let fg_alpha = if faint { 0.55 } else { 1.0 };
                let fg_linear = rgb_to_linear(fg_rgb, fg_alpha);

                // Underline / strikethrough / overline decorations.
                if flags != 0 {
                    let ul_kind = style.underline();
                    if ul_kind != 0 {
                        let ul_rgb = match style.underline_color {
                            StyleColor::None => fg_rgb,
                            StyleColor::Palette(idx) => colors.palette[usize::from(idx)],
                            StyleColor::Rgb(r, g, b) => Rgb::new(r, g, b),
                        };
                        let ul_color = rgb_to_linear(ul_rgb, fg_alpha);
                        self.push_underline(
                            ul_kind,
                            cell_x,
                            row_y,
                            cw * cell_span,
                            metrics,
                            ul_color,
                        );
                    }
                    if (flags & style_flags::STRIKETHROUGH) != 0 {
                        self.push_rect(
                            cell_x,
                            row_y + metrics.strikeout_pos_px,
                            cw * cell_span,
                            metrics.strikeout_thickness_px,
                            fg_linear,
                        );
                    }
                    if (flags & style_flags::OVERLINE) != 0 {
                        self.push_rect(
                            cell_x,
                            row_y,
                            cw * cell_span,
                            metrics.underline_thickness_px,
                            fg_linear,
                        );
                    }
                }

                if invisible {
                    continue;
                }

                let tag = cell.content_tag();
                if tag >= 2 {
                    continue;
                }
                let cp = cell.cp();
                if cp == 0 || cp == b' ' as u32 {
                    continue;
                }

                let font_style = FontStyle::from_flags(
                    (flags & style_flags::BOLD) != 0,
                    (flags & style_flags::ITALIC) != 0,
                );

                // Fast path for single printable ASCII codepoints.
                if tag == 0 && (0x21..=0x7E).contains(&cp) {
                    let cached = fonts.rasterize_ascii(cp as u8, font_style, atlas);
                    self.push_cached_glyph(cached, cell_x, row_y, metrics, fg_linear, 0.0, 0.0);
                    continue;
                }

                // Box drawing, block elements and Powerline separators are drawn
                // at the cell size by this crate instead of taken from a font, so
                // they tile and do not depend on what the font happens to cover.
                // No ASCII codepoint is among them, so the fast path above runs
                // first.
                if tag == 0
                    && let Some(cached) = crate::builtin::builtin_glyph(cp, metrics, atlas)
                {
                    self.push_cached_glyph(cached, cell_x, row_y, metrics, fg_linear, 0.0, 0.0);
                    continue;
                }

                // General Unicode / wide / grapheme cluster path.
                self.cluster_buf.clear();
                if let Some(ch) = char::from_u32(cp) {
                    self.cluster_buf.push(ch);
                }
                if tag == 1
                    && let Some(suffix) = row.graphemes.get(x)
                {
                    for &scp in suffix {
                        if let Some(ch) = char::from_u32(scp) {
                            self.cluster_buf.push(ch);
                        }
                    }
                }
                if self.cluster_buf.is_empty() {
                    continue;
                }
                let shaped = fonts.shape_cluster(
                    &self.cluster_buf,
                    font_style,
                    wide == CellWide::Wide,
                    atlas,
                );
                for pg in shaped {
                    self.push_cached_glyph(
                        pg.cached,
                        cell_x,
                        row_y,
                        metrics,
                        fg_linear,
                        pg.x_offset,
                        pg.y_offset,
                    );
                }
            }
        }

        // 4. Cursor geometry (drawn after cell backgrounds; block cursor sits behind glyphs
        // because rects render in Pass 1 and glyphs render in Pass 2).
        if cursor.visible
            && let Some(cc) = cursor_cell(state, metrics, padding)
        {
            let (x, y, w) = (cc.x_px, cc.y_px, cc.width_px);
            let col = rgb_to_linear(cursor_rgb, 1.0);
            let stroke = metrics.scale_factor.max(1.0).round();

            match effective_cursor_style {
                RenderCursorStyle::Block => {
                    self.push_rect(x, y, w, ch, col);
                }
                RenderCursorStyle::Bar => {
                    self.push_rect(x, y, (stroke * 2.0).min(cw), ch, col);
                }
                RenderCursorStyle::Underline => {
                    let h = (stroke * 2.0).min(ch);
                    self.push_rect(x, y + ch - h, w, h, col);
                }
                RenderCursorStyle::BlockHollow => {
                    self.push_rect(x, y, w, stroke, col);
                    self.push_rect(x, y + ch - stroke, w, stroke, col);
                    self.push_rect(x, y, stroke, ch, col);
                    self.push_rect(x + w - stroke, y, stroke, ch, col);
                }
            }
        }

        // 5. Finalize glyph UVs using the final atlas sizes (handles mid-frame atlas growth).
        let final_mask_inv = 1.0 / (atlas.mask_atlas().size() as f32);
        let final_color_inv = 1.0 / (atlas.color_atlas().size() as f32);
        for g in &mut self.glyphs {
            let inv = if g.kind == 1 {
                final_color_inv
            } else {
                final_mask_inv
            };
            g.uv_min[0] *= inv;
            g.uv_min[1] *= inv;
            g.uv_max[0] *= inv;
            g.uv_max[1] *= inv;
        }
    }

    #[inline]
    fn push_rect(&mut self, x: f32, y: f32, w: f32, h: f32, color: [f32; 4]) {
        if w <= 0.0 || h <= 0.0 {
            return;
        }
        self.rects.push(RectInstance {
            pos: [x, y],
            size: [w, h],
            color,
        });
    }

    #[allow(clippy::too_many_arguments)]
    #[inline]
    fn push_cached_glyph(
        &mut self,
        cached: CachedGlyph,
        cell_x: f32,
        row_y: f32,
        metrics: CellMetrics,
        color: [f32; 4],
        x_offset: f32,
        y_offset: f32,
    ) {
        if cached.width == 0 || cached.height == 0 {
            return;
        }
        let gx = (cell_x + x_offset + cached.left as f32).round();
        let gy = (row_y + metrics.baseline_px - y_offset - cached.top as f32).round();
        let kind = match cached.kind {
            AtlasKind::Mask => 0u32,
            AtlasKind::Color => 1u32,
        };
        // Store raw pixel atlas coordinates; step 5 normalizes against final atlas size.
        self.glyphs.push(GlyphInstance {
            pos: [gx, gy],
            size: [cached.width as f32, cached.height as f32],
            uv_min: [cached.atlas_x as f32, cached.atlas_y as f32],
            uv_max: [
                (cached.atlas_x + cached.width) as f32,
                (cached.atlas_y + cached.height) as f32,
            ],
            color,
            kind,
            _pad: [0; 3],
        });
    }

    fn push_underline(
        &mut self,
        kind: u8,
        x: f32,
        row_y: f32,
        w: f32,
        metrics: CellMetrics,
        color: [f32; 4],
    ) {
        let t = metrics.underline_thickness_px;
        let uy = row_y + metrics.underline_pos_px;
        match kind {
            // Double underline
            2 => {
                let gap = (t * 1.5).max(1.0);
                self.push_rect(x, (uy - gap).max(row_y), w, t, color);
                self.push_rect(
                    x,
                    (uy + gap * 0.5).min(row_y + metrics.height_px - t),
                    w,
                    t,
                    color,
                );
            }
            // Curly underline (approximated with stepped wave segments)
            3 => {
                let segs = 4usize;
                let seg_w = w / (segs as f32);
                let amp = (t * 0.75).max(1.0);
                for i in 0..segs {
                    let dy = if i % 2 == 0 { -amp } else { amp };
                    self.push_rect(x + (i as f32) * seg_w, uy + dy, seg_w, t, color);
                }
            }
            // Dotted underline
            4 => {
                let dot = (t * 1.5).max(1.0);
                let mut cx = x;
                while cx < x + w {
                    self.push_rect(cx, uy, dot.min(x + w - cx), t, color);
                    cx += dot * 2.0;
                }
            }
            // Dashed underline
            5 => {
                let dash = (w * 0.35).max(t);
                self.push_rect(x, uy, dash, t, color);
                self.push_rect(x + w * 0.55, uy, dash.min(w * 0.45), t, color);
            }
            // Single underline (default)
            _ => {
                self.push_rect(x, uy, w, t, color);
            }
        }
    }
}

/// Convert 8-bit sRGB channel to linear `[0.0, 1.0]` for sRGB render targets.
#[inline]
pub fn srgb_channel_to_linear(c: u8) -> f32 {
    let s = f32::from(c) / 255.0;
    if s <= 0.04045 {
        s / 12.92
    } else {
        ((s + 0.055) / 1.055).powf(2.4)
    }
}

#[inline]
pub fn rgb_to_linear(rgb: Rgb, alpha: f32) -> [f32; 4] {
    [
        srgb_channel_to_linear(rgb.r),
        srgb_channel_to_linear(rgb.g),
        srgb_channel_to_linear(rgb.b),
        alpha,
    ]
}

#[cfg(test)]
mod tests {
    use super::*;
    use nd7term::{Config, ScreenPoint, Selection, Terminal};

    #[test]
    fn builds_rects_and_glyphs_from_render_state() {
        let mut term = Terminal::new(Config::new(40, 10));
        term.feed(b"\x1b[1;31;44mHello\x1b[0m \x1b[4mWorld\x1b[0m");
        assert!(term.set_selection(Selection::new(
            ScreenPoint::new(0, 0),
            ScreenPoint::new(0, 4),
            false,
        )));

        let mut render_state = RenderState::new();
        render_state.update(&mut term);

        let mut fonts = FontEngine::new(14.0, 2.0, None);
        let mut atlas = GlyphAtlas::new();
        let mut scene = Scene::new();
        scene.build(&render_state, &mut fonts, &mut atlas, true, (8.0, 8.0));

        // Should have merged background rect for "Hello", selection rect, underline rects for "World", and cursor rect.
        assert!(scene.rects.len() >= 4, "rects={}", scene.rects.len());
        if fonts.loaded_font_count() > 0 {
            assert_eq!(scene.glyphs.len(), 10, "5 + 5 visible non-space chars");
            // UVs must be normalized in [0.0, 1.0].
            for g in &scene.glyphs {
                assert!(g.uv_min[0] >= 0.0 && g.uv_max[0] <= 1.0);
                assert!(g.uv_min[1] >= 0.0 && g.uv_max[1] <= 1.0);
            }
        }
    }

    #[test]
    fn block_cursor_rect_matches_cursor_cell() {
        let mut term = Terminal::new(Config::new(40, 10));
        term.feed(b"ab");

        let mut render_state = RenderState::new();
        render_state.update(&mut term);

        let mut fonts = FontEngine::new(14.0, 2.0, None);
        let mut atlas = GlyphAtlas::new();
        let mut scene = Scene::new();
        let padding = (8.0, 8.0);
        scene.build(&render_state, &mut fonts, &mut atlas, true, padding);

        let cell =
            cursor_cell(&render_state, fonts.metrics(), padding).expect("cursor in viewport");
        // Unstyled text pushes no background or selection rects, so the block cursor is the
        // only rect, and it must cover exactly the cell `cursor_cell` reports.
        assert_eq!(scene.rects.len(), 1, "rects={}", scene.rects.len());
        assert_eq!(scene.rects[0].pos, [cell.x_px, cell.y_px]);
        assert_eq!(scene.rects[0].size, [cell.width_px, cell.height_px]);
    }
}
