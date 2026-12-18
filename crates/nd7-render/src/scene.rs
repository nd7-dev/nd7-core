//! Scene builder converting `nd7term::RenderState` into instanced GPU primitives.
//!
//! Emits two flat instance buffers per frame:
//! - [`RectInstance`]: cell backgrounds (run-merged), selection overlays,
//!   underlines/strikethrough/overline, and cursor geometry.
//! - [`GlyphInstance`]: monochrome mask and color emoji glyph quads referencing
//!   [`GlyphAtlas`].

use bytemuck::{Pod, Zeroable};
use nd7term::grid::{CellWide, PackedRow, StyleColor, style_flags};
use nd7term::render::{RenderCursorStyle, RenderCursorViewport, RenderDirty};
use nd7term::{RenderState, Rgb};

use crate::atlas::{AtlasKind, CachedGlyph, GlyphAtlas};
use crate::cursor_anim::{CursorQuadInstance, CursorTarget};
use crate::font::{CellMetrics, FontEngine, FontStyle};
use crate::layout::{
    LayoutEngine, RowBidiMap, RowLayout, paragraph_bounds, row_bidi_map, row_is_fast_ltr,
};

/// Selection highlight overlay tint (linear RGBA, translucent blue).
const SELECTION_BG: [f32; 4] = [0.12, 0.28, 0.68, 0.42];
/// Search match highlight tints (passive amber, active bright orange).
const SEARCH_MATCH_BG: [f32; 4] = [0.78, 0.56, 0.10, 0.34];
const SEARCH_ACTIVE_BG: [f32; 4] = [0.95, 0.48, 0.08, 0.62];
/// Hover underline tint for Cmd-clickable links.
const LINK_UNDERLINE_COLOR: [f32; 4] = [0.43, 0.66, 0.99, 0.92];

/// Viewport-relative highlight span emitted for terminal search matches.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct HighlightSpan {
    pub vp_row: u16,
    pub start_col: u16,
    pub end_col: u16,
    pub active: bool,
}

/// Viewport-relative underline span emitted for a Cmd-hovered URL or file path.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct HoverUnderline {
    pub vp_row: u16,
    pub start_col: u16,
    pub end_col: u16,
}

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

/// Resolve a cursor viewport position to `(row_idx, logical_head_col, is_wide)`.
/// When the cursor sits on the trailing half (`SpacerTail`) of a wide character,
/// snap to the wide head at `col - 1` (matching Ghostty's wide-cell cursor).
#[inline]
fn resolve_cursor_span(
    rows: &[nd7term::render::RenderRow],
    cv: RenderCursorViewport,
    vp_cols: usize,
) -> Option<(usize, u16, bool)> {
    let row = usize::from(cv.y);
    let col = usize::from(cv.x);
    if row >= rows.len() || col >= vp_cols {
        return None;
    }
    if cv.wide_tail
        && col > 0
        && rows[row]
            .raws
            .get(col - 1)
            .is_some_and(|c| c.wide() == CellWide::Wide)
    {
        return Some((row, cv.x - 1, true));
    }
    let wide = rows[row]
        .raws
        .get(col)
        .is_some_and(|c| c.wide() == CellWide::Wide);
    Some((row, cv.x, wide))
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

    let (row, head_col, wide) = resolve_cursor_span(rows, cv, usize::from(state.cols()))?;
    let bidi = row_bidi_map(rows, row, usize::from(state.cols()));
    let vis_col = if wide {
        bidi.logical_to_visual(head_col)
            .min(bidi.logical_to_visual(head_col.saturating_add(1)))
    } else {
        bidi.logical_to_visual(head_col)
    };
    Some(CursorCell {
        col: vis_col,
        row: cv.y,
        x_px: padding.0 + f32::from(vis_col) * metrics.width_px,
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

/// Per-row invalidation metadata and slice ranges into `Scene`'s flat instance buffers.
#[derive(Default)]
struct RowMeta {
    valid: bool,
    was_fast: bool,
    id: [u64; 2],
    raw: PackedRow,
    selection: Option<(u16, u16)>,
    block_cursor_col: Option<u16>,
    rect_range: std::ops::Range<usize>,
    glyph_range: std::ops::Range<usize>,
}

/// Controls whether [`Scene`] emits static cursor rects into `rects` or leaves
/// cursor rendering to [`Scene::cursor_quads`] driven by [`crate::cursor_anim::CursorAnimator`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CursorRenderMode {
    /// Emit static cursor rectangles in `Scene::rects` (default, pixel-identical to legacy path).
    Static,
    /// Omit static cursor rectangles; cursor geometry is supplied externally in `Scene::cursor_quads`.
    /// `invert_block_cursor` controls whether the target block-cursor cell inverts its glyph color.
    External { invert_block_cursor: bool },
}

/// Reusable CPU-side scene buffers ready for upload to `wgpu`.
pub struct Scene {
    /// Linear premultiplied RGBA clear color (default terminal background * opacity).
    pub clear_color: [f64; 4],
    /// Default background opacity in `0.0..=1.0` (`1.0` = fully opaque).
    background_opacity: f32,
    /// Whether OpenType programming ligatures (`calt`/`liga`) are enabled for
    /// ASCII operator runs when supported by the primary font face.
    ligatures: bool,
    pub rects: Vec<RectInstance>,
    /// Animated cursor / smear / comet quads rendered in Pass 1b (between rects and glyphs).
    pub cursor_quads: Vec<CursorQuadInstance>,
    pub glyphs: Vec<GlyphInstance>,
    /// Previous frame's flat buffers, swapped in on partial updates so clean rows
    /// copy directly from contiguous slices without per-row heap vectors or double
    /// writes on full-frame rebuilds.
    prev_rects: Vec<RectInstance>,
    prev_glyphs: Vec<GlyphInstance>,
    layout: LayoutEngine,
    row_layouts: Vec<RowLayout>,
    row_meta: Vec<RowMeta>,
    // Global cache invalidation keys for `row_meta` and assembled buffers.
    cache_state_ptr: usize,
    cache_cols: usize,
    cache_rows: usize,
    cache_padding: (f32, f32),
    cache_font_gen: (u16, u64),
    cache_atlas_gen: (u64, u64),
    cache_default_bg: Rgb,
    cache_default_fg: Rgb,
    cache_translucent: bool,
    cache_ligatures: bool,
    cache_assembled: bool,
    cache_cursor: (
        Option<RenderCursorViewport>,
        RenderCursorStyle,
        Rgb,
        CursorRenderMode,
    ),
    /// Resolved visual cursor target from the most recent `build*` call.
    last_cursor_target: Option<CursorTarget>,
    /// Length of `self.rects` right after `build()` completes (before ephemeral
    /// search/hover-link overlay rects are appended).
    base_rects_len: usize,
}

impl Default for Scene {
    fn default() -> Self {
        Self::new()
    }
}

impl Scene {
    pub fn new() -> Self {
        Self {
            clear_color: [0.0, 0.0, 0.0, 1.0],
            background_opacity: 1.0,
            ligatures: true,
            rects: Vec::with_capacity(256),
            cursor_quads: Vec::with_capacity(4),
            glyphs: Vec::with_capacity(2048),
            prev_rects: Vec::new(),
            prev_glyphs: Vec::new(),
            layout: LayoutEngine::new(),
            row_layouts: Vec::new(),
            row_meta: Vec::new(),
            cache_state_ptr: 0,
            cache_cols: 0,
            cache_rows: 0,
            cache_padding: (0.0, 0.0),
            cache_font_gen: (0, 0),
            cache_atlas_gen: (0, 0),
            cache_default_bg: Rgb::new(0, 0, 0),
            cache_default_fg: Rgb::new(0, 0, 0),
            cache_translucent: false,
            cache_ligatures: false,
            cache_assembled: false,
            cache_cursor: (
                None,
                RenderCursorStyle::Block,
                Rgb::new(0, 0, 0),
                CursorRenderMode::Static,
            ),
            last_cursor_target: None,
            base_rects_len: 0,
        }
    }

    /// Configure default background opacity (`0.0..=1.0`; non-finite defaults to `1.0`).
    pub fn set_background_opacity(&mut self, opacity: f32) {
        self.background_opacity = if opacity.is_finite() {
            opacity.clamp(0.0, 1.0)
        } else {
            1.0
        };
    }

    /// Enable or disable OpenType programming ligatures (`calt`/`liga`) on ASCII runs.
    /// Returns `true` if the setting changed.
    pub fn set_ligatures(&mut self, enabled: bool) -> bool {
        if self.ligatures == enabled {
            return false;
        }
        self.ligatures = enabled;
        true
    }

    /// Map a visual column on viewport row `vp_row` back to its logical grid
    /// column, using the bidi layout of the last rendered frame.
    pub fn visual_to_logical(&self, vp_row: u16, visual_col: u16) -> u16 {
        self.row_layouts
            .get(usize::from(vp_row))
            .map_or(visual_col, |rl| rl.bidi.visual_to_logical(visual_col))
    }

    /// Like [`Scene::visual_to_logical`], also reporting whether the visual
    /// column lies inside an RTL bidi run.
    pub(crate) fn visual_to_logical_dir(&self, vp_row: u16, visual_col: u16) -> (u16, bool) {
        self.row_layouts
            .get(usize::from(vp_row))
            .map_or((visual_col, false), |rl| {
                (
                    rl.bidi.visual_to_logical(visual_col),
                    rl.bidi.visual_is_rtl(visual_col),
                )
            })
    }

    /// Rebuild `rects` and `glyphs` from `state` using `fonts` and `atlas`,
    /// reusing cached primitives for clean rows (static cursor mode).
    pub fn build(
        &mut self,
        state: &RenderState,
        fonts: &mut FontEngine,
        atlas: &mut GlyphAtlas,
        focused: bool,
        padding: (f32, f32),
    ) {
        let _ = self.build_with_cursor_mode(
            state,
            fonts,
            atlas,
            focused,
            padding,
            CursorRenderMode::Static,
        );
    }

    /// Rebuild `rects` and `glyphs` from `state` with explicit [`CursorRenderMode`],
    /// returning the resolved visual [`CursorTarget`] (or `None` when hidden/offscreen).
    pub fn build_with_cursor_mode(
        &mut self,
        state: &RenderState,
        fonts: &mut FontEngine,
        atlas: &mut GlyphAtlas,
        focused: bool,
        padding: (f32, f32),
        cursor_mode: CursorRenderMode,
    ) -> Option<CursorTarget> {
        let colors = state.colors();
        let default_bg = colors.background;
        let default_fg = colors.foreground;
        let op = f64::from(self.background_opacity);
        let clear = rgb_to_linear(default_bg, 1.0);
        self.clear_color = [
            f64::from(clear[0]) * op,
            f64::from(clear[1]) * op,
            f64::from(clear[2]) * op,
            op,
        ];

        let metrics = fonts.metrics();
        let cw = metrics.width_px;
        let ch = metrics.height_px;

        let overscan_above = usize::from(state.overscan().above);
        let vp_rows = usize::from(state.rows());
        let vp_cols = usize::from(state.cols());
        let all_rows = state.row_data();
        if overscan_above >= all_rows.len() {
            self.rects.clear();
            self.cursor_quads.clear();
            self.glyphs.clear();
            self.cache_assembled = false;
            self.last_cursor_target = None;
            return None;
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

        let state_ptr = (state as *const RenderState) as usize;
        let mut font_gen = (fonts.engine_id(), fonts.cache_generation());
        let mut start_atlas_gen = (
            atlas.mask_atlas().generation(),
            atlas.color_atlas().generation(),
        );

        let translucent = self.background_opacity < 1.0;
        let active_ligatures = self.ligatures && fonts.has_programming_ligatures();
        let invalidate_all = state.dirty() == RenderDirty::Full
            || self.cache_state_ptr != state_ptr
            || self.cache_cols != vp_cols
            || self.cache_rows != rows.len()
            || self.cache_padding != padding
            || self.cache_font_gen != font_gen
            || self.cache_atlas_gen != start_atlas_gen
            || self.cache_default_bg != default_bg
            || self.cache_default_fg != default_fg
            || self.cache_translucent != translucent
            || self.cache_ligatures != active_ligatures;

        if self.row_layouts.len() < rows.len() {
            self.row_layouts.resize_with(rows.len(), RowLayout::default);
        } else {
            self.row_layouts.truncate(rows.len());
        }
        if self.row_meta.len() < rows.len() {
            self.row_meta.resize_with(rows.len(), RowMeta::default);
        } else {
            self.row_meta.truncate(rows.len());
        }
        if invalidate_all {
            for rm in &mut self.row_meta {
                rm.valid = false;
            }
            self.cache_assembled = false;
        }

        let resolved_cursor = cursor_vp.and_then(|cv| resolve_cursor_span(rows, cv, vp_cols));
        let invert_block_cursor = match cursor_mode {
            CursorRenderMode::Static => true,
            CursorRenderMode::External {
                invert_block_cursor,
            } => invert_block_cursor,
        };
        let wanted_block_col = |r: usize| -> Option<u16> {
            if invert_block_cursor && effective_cursor_style == RenderCursorStyle::Block {
                resolved_cursor
                    .filter(|&(row, _, _)| row == r)
                    .map(|(_, head_col, _)| head_col)
            } else {
                None
            }
        };

        let cur_key = (cursor_vp, effective_cursor_style, cursor_rgb, cursor_mode);

        // O(rows) early exit when zero rows changed and cursor is unchanged.
        // Checked BEFORE `row_is_fast_ltr` so unchanged ASCII screens do zero cell scanning.
        if !invalidate_all && self.cache_assembled {
            let any_row_changed = rows.iter().enumerate().any(|(r, row)| {
                let rm = &self.row_meta[r];
                !rm.valid
                    || row.dirty
                    || rm.id != row.id
                    || rm.raw != row.raw
                    || rm.selection != row.selection
                    || rm.block_cursor_col != wanted_block_col(r)
            });
            if !any_row_changed && self.cache_cursor == cur_key {
                self.rects.truncate(self.base_rects_len);
                if matches!(cursor_mode, CursorRenderMode::Static) {
                    self.cursor_quads.clear();
                }
                return self.last_cursor_target;
            }
        }

        // Loop runs once in steady state; repeats at most once if an atlas grows
        // or evicts mid-frame so every cached UV matches the final atlas size.
        loop {
            let mask_inv = 1.0 / (atlas.mask_atlas().size() as f32);
            let color_inv = 1.0 / (atlas.color_atlas().size() as f32);

            let can_reuse_prev = self.cache_assembled && !invalidate_all;
            if can_reuse_prev {
                std::mem::swap(&mut self.rects, &mut self.prev_rects);
                std::mem::swap(&mut self.glyphs, &mut self.prev_glyphs);
            }
            self.rects.clear();
            self.glyphs.clear();

            let mut y = 0usize;
            while y < rows.len() {
                let para_range = paragraph_bounds(rows, y);

                // Check paragraph cleanliness BEFORE scanning cells with `row_is_fast_ltr`.
                let para_clean = can_reuse_prev
                    && (para_range.start..para_range.end).all(|r| {
                        let rm = &self.row_meta[r];
                        let row = &rows[r];
                        rm.valid
                            && !row.dirty
                            && rm.id == row.id
                            && rm.raw == row.raw
                            && rm.selection == row.selection
                            && rm.block_cursor_col == wanted_block_col(r)
                    });

                if para_clean {
                    // Copy clean rows directly from `prev_rects` / `prev_glyphs` in one
                    // contiguous slice per paragraph (and consecutive clean paragraphs are
                    // already adjacent in `prev_*`).
                    let first_r = self.row_meta[para_range.start].rect_range.start;
                    let last_r = self.row_meta[para_range.end - 1].rect_range.end;
                    let first_g = self.row_meta[para_range.start].glyph_range.start;
                    let last_g = self.row_meta[para_range.end - 1].glyph_range.end;
                    let new_r_base = self.rects.len();
                    let new_g_base = self.glyphs.len();
                    self.rects
                        .extend_from_slice(&self.prev_rects[first_r..last_r]);
                    self.glyphs
                        .extend_from_slice(&self.prev_glyphs[first_g..last_g]);
                    for r in para_range.clone() {
                        let rm = &mut self.row_meta[r];
                        let r_len = rm.rect_range.len();
                        let g_len = rm.glyph_range.len();
                        let r_off = rm.rect_range.start - first_r;
                        let g_off = rm.glyph_range.start - first_g;
                        rm.rect_range = (new_r_base + r_off)..(new_r_base + r_off + r_len);
                        rm.glyph_range = (new_g_base + g_off)..(new_g_base + g_off + g_len);
                    }
                    y = para_range.end;
                    continue;
                }

                let fast_para = rows[para_range.clone()]
                    .iter()
                    .all(|r| row_is_fast_ltr(r, vp_cols, active_ligatures));

                if fast_para {
                    for row_idx in para_range.clone() {
                        let row = &rows[row_idx];
                        let block_col = wanted_block_col(row_idx);
                        let rm = &mut self.row_meta[row_idx];
                        let clean = can_reuse_prev
                            && rm.valid
                            && rm.was_fast
                            && !row.dirty
                            && rm.id == row.id
                            && rm.raw == row.raw
                            && rm.selection == row.selection
                            && rm.block_cursor_col == block_col;
                        if clean {
                            let r0 = self.rects.len();
                            let g0 = self.glyphs.len();
                            self.rects
                                .extend_from_slice(&self.prev_rects[rm.rect_range.clone()]);
                            self.glyphs
                                .extend_from_slice(&self.prev_glyphs[rm.glyph_range.clone()]);
                            rm.rect_range = r0..self.rects.len();
                            rm.glyph_range = g0..self.glyphs.len();
                            continue;
                        }
                        self.row_layouts[row_idx].bidi = RowBidiMap::identity();
                        self.row_layouts[row_idx].glyphs.clear();
                        let r0 = self.rects.len();
                        let g0 = self.glyphs.len();
                        build_fast_row(
                            row_idx,
                            row,
                            vp_cols,
                            colors,
                            default_bg,
                            default_fg,
                            translucent,
                            metrics,
                            padding,
                            block_col,
                            fonts,
                            atlas,
                            mask_inv,
                            color_inv,
                            &mut self.rects,
                            &mut self.glyphs,
                        );
                        rm.valid = true;
                        rm.was_fast = true;
                        rm.id = row.id;
                        rm.raw = row.raw;
                        rm.selection = row.selection;
                        rm.block_cursor_col = block_col;
                        rm.rect_range = r0..self.rects.len();
                        rm.glyph_range = g0..self.glyphs.len();
                    }
                } else {
                    let block_cursor_row_col = if invert_block_cursor
                        && effective_cursor_style == RenderCursorStyle::Block
                    {
                        resolved_cursor.map(|(r, head_col, _)| (r, head_col))
                    } else {
                        None
                    };
                    self.layout.layout_paragraph(
                        rows,
                        para_range.clone(),
                        vp_cols,
                        active_ligatures,
                        block_cursor_row_col,
                        fonts,
                        atlas,
                        &mut self.row_layouts[para_range.clone()],
                    );
                    for row_idx in para_range.clone() {
                        let row = &rows[row_idx];
                        let block_col = wanted_block_col(row_idx);
                        let r0 = self.rects.len();
                        let g0 = self.glyphs.len();
                        build_shaped_row(
                            row_idx,
                            row,
                            &self.row_layouts[row_idx],
                            vp_cols,
                            colors,
                            default_bg,
                            default_fg,
                            translucent,
                            metrics,
                            padding,
                            block_col,
                            atlas,
                            mask_inv,
                            color_inv,
                            &mut self.rects,
                            &mut self.glyphs,
                        );
                        let rm = &mut self.row_meta[row_idx];
                        rm.valid = true;
                        rm.was_fast = false;
                        rm.id = row.id;
                        rm.raw = row.raw;
                        rm.selection = row.selection;
                        rm.block_cursor_col = block_col;
                        rm.rect_range = r0..self.rects.len();
                        rm.glyph_range = g0..self.glyphs.len();
                    }
                }

                y = para_range.end;
            }

            let end_atlas_gen = (
                atlas.mask_atlas().generation(),
                atlas.color_atlas().generation(),
            );
            if end_atlas_gen == start_atlas_gen {
                break;
            }
            // Atlas resized or evicted mid-frame: resync FontEngine caches against
            // the cleared/resized atlas, invalidate cached row UVs, and re-emit once.
            fonts.sync_atlas(atlas);
            font_gen = (fonts.engine_id(), fonts.cache_generation());
            start_atlas_gen = end_atlas_gen;
            for rm in &mut self.row_meta {
                rm.valid = false;
            }
            self.cache_assembled = false;
        }

        // 4. Cursor geometry (drawn after cell backgrounds; block cursor sits behind glyphs
        // because rects render in Pass 1 and glyphs render in Pass 2). Uses the already-built
        // `row_layouts[row].bidi` so we do not re-run UAX #9 bidi for the cursor row.
        let cursor_target = resolved_cursor.map(|(row, head_col, wide)| {
            let bidi = &self.row_layouts[row].bidi;
            let vis_col = if wide {
                bidi.logical_to_visual(head_col)
                    .min(bidi.logical_to_visual(head_col.saturating_add(1)))
            } else {
                bidi.logical_to_visual(head_col)
            };
            let cell_x = padding.0 + f32::from(vis_col) * cw;
            let cell_y = padding.1 + (row as f32) * ch;
            let span_w = cw * if wide { 2.0 } else { 1.0 };
            let col_lin = rgb_to_linear(cursor_rgb, 1.0);
            let stroke = metrics.scale_factor.max(1.0).round();
            let (sx, sy, sw, sh) = CursorTarget::shape_rect(
                cell_x,
                cell_y,
                span_w,
                cw,
                ch,
                stroke,
                effective_cursor_style,
            );
            CursorTarget {
                col: vis_col,
                row: row as u16,
                x: sx,
                y: sy,
                w: sw,
                h: sh,
                style: effective_cursor_style,
                color: col_lin,
            }
        });

        match cursor_mode {
            CursorRenderMode::Static => {
                self.cursor_quads.clear();
                if let Some(t) = cursor_target {
                    let stroke = metrics.scale_factor.max(1.0).round();
                    match t.style {
                        RenderCursorStyle::Block
                        | RenderCursorStyle::Bar
                        | RenderCursorStyle::Underline => {
                            push_rect(&mut self.rects, t.x, t.y, t.w, t.h, t.color);
                        }
                        RenderCursorStyle::BlockHollow => {
                            push_rect(&mut self.rects, t.x, t.y, t.w, stroke, t.color);
                            push_rect(
                                &mut self.rects,
                                t.x,
                                t.y + t.h - stroke,
                                t.w,
                                stroke,
                                t.color,
                            );
                            push_rect(&mut self.rects, t.x, t.y, stroke, t.h, t.color);
                            push_rect(
                                &mut self.rects,
                                t.x + t.w - stroke,
                                t.y,
                                stroke,
                                t.h,
                                t.color,
                            );
                        }
                    }
                }
            }
            CursorRenderMode::External { .. } => {}
        }

        self.cache_state_ptr = state_ptr;
        self.cache_cols = vp_cols;
        self.cache_rows = rows.len();
        self.cache_padding = padding;
        self.cache_font_gen = font_gen;
        self.cache_atlas_gen = start_atlas_gen;
        self.cache_default_bg = default_bg;
        self.cache_default_fg = default_fg;
        self.cache_translucent = translucent;
        self.cache_ligatures = active_ligatures;
        self.cache_assembled = true;
        self.cache_cursor = cur_key;
        self.last_cursor_target = cursor_target;
        self.base_rects_len = self.rects.len();
        cursor_target
    }

    /// Returns `true` if the shared glyph atlas has grown or evicted since this
    /// scene's cached glyph UVs were built.
    #[inline]
    pub fn is_atlas_stale(&self, atlas: &GlyphAtlas) -> bool {
        self.cache_atlas_gen
            != (
                atlas.mask_atlas().generation(),
                atlas.color_atlas().generation(),
            )
    }

    /// Replaces ephemeral overlay rects (search match highlights and hovered
    /// link underline) on top of the current built frame without invalidating
    /// per-row geometry caches.
    pub fn apply_overlays(
        &mut self,
        highlights: &[HighlightSpan],
        hover_link: Option<HoverUnderline>,
        metrics: CellMetrics,
        padding: (f32, f32),
    ) {
        self.rects.truncate(self.base_rects_len);
        let cw = metrics.width_px;
        let ch = metrics.height_px;
        let (pad_x, pad_y) = padding;

        for span in highlights {
            if span.end_col < span.start_col {
                continue;
            }
            let x = pad_x + f32::from(span.start_col) * cw;
            let y = pad_y + f32::from(span.vp_row) * ch;
            let w = f32::from(span.end_col - span.start_col + 1) * cw;
            let color = if span.active {
                SEARCH_ACTIVE_BG
            } else {
                SEARCH_MATCH_BG
            };
            push_rect(&mut self.rects, x, y, w, ch, color);
        }

        if let Some(link) = hover_link
            && link.end_col >= link.start_col
        {
            let stroke = metrics.scale_factor.max(1.0).round();
            let x = pad_x + f32::from(link.start_col) * cw;
            let y = pad_y + f32::from(link.vp_row) * ch + (ch - stroke).max(0.0);
            let w = f32::from(link.end_col - link.start_col + 1) * cw;
            push_rect(&mut self.rects, x, y, w, stroke, LINK_UNDERLINE_COLOR);
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn build_fast_row(
    y: usize,
    row: &nd7term::render::RenderRow,
    vp_cols: usize,
    colors: &nd7term::render::RenderColors,
    default_bg: Rgb,
    default_fg: Rgb,
    translucent: bool,
    metrics: CellMetrics,
    padding: (f32, f32),
    block_cursor_col: Option<u16>,
    fonts: &mut FontEngine,
    atlas: &mut GlyphAtlas,
    mask_inv: f32,
    color_inv: f32,
    out_rects: &mut Vec<RectInstance>,
    out_glyphs: &mut Vec<GlyphInstance>,
) {
    let cw = metrics.width_px;
    let ch = metrics.height_px;
    let (pad_x, pad_y) = padding;
    let row_y = pad_y + (y as f32) * ch;
    let cols = vp_cols.min(row.raws.len());

    // 1. Run-merged non-default cell backgrounds (plus explicit backgrounds when translucent).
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
        let explicit_bg = row.cell_bg_rgb(x, &colors.palette);
        let bg = if inverse {
            row.cell_fg_rgb(x, &colors.palette).unwrap_or(default_fg)
        } else {
            explicit_bg.unwrap_or(default_bg)
        };
        let emit_bg = bg != default_bg || (translucent && (inverse || explicit_bg.is_some()));

        if emit_bg {
            match run_start {
                Some(_) if run_rgb == bg => {}
                Some(start) => {
                    push_rect(
                        out_rects,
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
            push_rect(
                out_rects,
                pad_x + (start as f32) * cw,
                row_y,
                ((x - start) as f32) * cw,
                ch,
                rgb_to_linear(run_rgb, 1.0),
            );
        }
    }
    if let Some(start) = run_start {
        push_rect(
            out_rects,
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
            push_rect(
                out_rects,
                pad_x + (s as f32) * cw,
                row_y,
                ((e - s) as f32) * cw,
                ch,
                SELECTION_BG,
            );
        }
    }

    // 3. Cells: decorations + ASCII / built-in glyphs.
    for x in 0..cols {
        let cell = row.raws[x];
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

        if block_cursor_col.is_some_and(|cx| usize::from(cx) == x) {
            fg_rgb = default_bg;
        }

        let fg_alpha = if faint { 0.55 } else { 1.0 };
        let fg_linear = rgb_to_linear(fg_rgb, fg_alpha);

        if !invisible && flags != 0 {
            push_cell_decorations(
                out_rects, out_glyphs, &style, colors, fg_rgb, fg_alpha, fg_linear, cell_x, row_y,
                1, metrics, atlas, mask_inv, color_inv,
            );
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

        if (0x21..=0x7E).contains(&cp) {
            let cached = fonts.rasterize_ascii(cp as u8, font_style, atlas);
            push_cached_glyph(
                out_glyphs, cached, cell_x, row_y, metrics, fg_linear, 0.0, 0.0, mask_inv,
                color_inv,
            );
            continue;
        }

        if let Some(cached) = crate::builtin::builtin_glyph(cp, metrics, atlas) {
            push_cached_glyph(
                out_glyphs, cached, cell_x, row_y, metrics, fg_linear, 0.0, 0.0, mask_inv,
                color_inv,
            );
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn build_shaped_row(
    y: usize,
    row: &nd7term::render::RenderRow,
    row_layout: &RowLayout,
    vp_cols: usize,
    colors: &nd7term::render::RenderColors,
    default_bg: Rgb,
    default_fg: Rgb,
    translucent: bool,
    metrics: CellMetrics,
    padding: (f32, f32),
    block_cursor_col: Option<u16>,
    atlas: &mut GlyphAtlas,
    mask_inv: f32,
    color_inv: f32,
    out_rects: &mut Vec<RectInstance>,
    out_glyphs: &mut Vec<GlyphInstance>,
) {
    let cw = metrics.width_px;
    let ch = metrics.height_px;
    let (pad_x, pad_y) = padding;
    let row_y = pad_y + (y as f32) * ch;
    let cols = vp_cols.min(row.raws.len());

    // 1. Run-merged non-default cell backgrounds in visual order (plus explicit when translucent).
    let mut run_start: Option<usize> = None;
    let mut run_rgb = default_bg;
    for vis_x in 0..cols {
        let x = usize::from(row_layout.bidi.visual_to_logical(vis_x as u16));
        let cell = row.raws[x];
        let style = if cell.style_id() != 0 {
            row.styles.get(x).copied().unwrap_or_default()
        } else {
            Default::default()
        };
        let inverse = (style.flags & style_flags::INVERSE) != 0;
        let explicit_bg = row.cell_bg_rgb(x, &colors.palette);
        let bg = if inverse {
            row.cell_fg_rgb(x, &colors.palette).unwrap_or(default_fg)
        } else {
            explicit_bg.unwrap_or(default_bg)
        };
        let emit_bg = bg != default_bg || (translucent && (inverse || explicit_bg.is_some()));

        if emit_bg {
            match run_start {
                Some(_) if run_rgb == bg => {}
                Some(start) => {
                    push_rect(
                        out_rects,
                        pad_x + (start as f32) * cw,
                        row_y,
                        ((vis_x - start) as f32) * cw,
                        ch,
                        rgb_to_linear(run_rgb, 1.0),
                    );
                    run_start = Some(vis_x);
                    run_rgb = bg;
                }
                None => {
                    run_start = Some(vis_x);
                    run_rgb = bg;
                }
            }
        } else if let Some(start) = run_start.take() {
            push_rect(
                out_rects,
                pad_x + (start as f32) * cw,
                row_y,
                ((vis_x - start) as f32) * cw,
                ch,
                rgb_to_linear(run_rgb, 1.0),
            );
        }
    }
    if let Some(start) = run_start {
        push_rect(
            out_rects,
            pad_x + (start as f32) * cw,
            row_y,
            ((cols - start) as f32) * cw,
            ch,
            rgb_to_linear(run_rgb, 1.0),
        );
    }

    // 2. Selection highlight mapped from logical range to visual column spans.
    if let Some((sel_start, sel_end)) = row.selection {
        if row_layout.bidi.is_identity() {
            let s = usize::from(sel_start).min(cols);
            let e = (usize::from(sel_end) + 1).min(cols);
            if s < e {
                push_rect(
                    out_rects,
                    pad_x + (s as f32) * cw,
                    row_y,
                    ((e - s) as f32) * cw,
                    ch,
                    SELECTION_BG,
                );
            }
        } else {
            let mut span_start: Option<usize> = None;
            for vis_x in 0..cols {
                let lc = row_layout.bidi.visual_to_logical(vis_x as u16);
                let selected = lc >= sel_start && lc <= sel_end;
                if selected {
                    if span_start.is_none() {
                        span_start = Some(vis_x);
                    }
                } else if let Some(start) = span_start.take() {
                    push_rect(
                        out_rects,
                        pad_x + (start as f32) * cw,
                        row_y,
                        ((vis_x - start) as f32) * cw,
                        ch,
                        SELECTION_BG,
                    );
                }
            }
            if let Some(start) = span_start {
                push_rect(
                    out_rects,
                    pad_x + (start as f32) * cw,
                    row_y,
                    ((cols - start) as f32) * cw,
                    ch,
                    SELECTION_BG,
                );
            }
        }
    }

    // 3. Cell decorations (underline, strikethrough, overline) at visual positions.
    for x in 0..cols {
        let cell = row.raws[x];
        let wide = cell.wide();
        if matches!(wide, CellWide::SpacerTail | CellWide::SpacerHead) {
            continue;
        }
        if cell.style_id() == 0 {
            continue;
        }
        let style = row.styles.get(x).copied().unwrap_or_default();
        let flags = style.flags;
        if flags == 0 || (flags & style_flags::INVISIBLE) != 0 {
            continue;
        }
        let inverse = (flags & style_flags::INVERSE) != 0;
        let faint = (flags & style_flags::FAINT) != 0;
        let mut fg_rgb = row.cell_fg_rgb(x, &colors.palette).unwrap_or(default_fg);
        let bg_rgb = row.cell_bg_rgb(x, &colors.palette).unwrap_or(default_bg);
        if inverse {
            fg_rgb = bg_rgb;
        }
        if block_cursor_col.is_some_and(|cx| usize::from(cx) == x) {
            fg_rgb = default_bg;
        }
        let fg_alpha = if faint { 0.55 } else { 1.0 };
        let fg_linear = rgb_to_linear(fg_rgb, fg_alpha);

        let cell_cols = if wide == CellWide::Wide { 2u32 } else { 1u32 };
        let vis_x = if wide == CellWide::Wide {
            row_layout
                .bidi
                .logical_to_visual(x as u16)
                .min(row_layout.bidi.logical_to_visual(x as u16 + 1))
        } else {
            row_layout.bidi.logical_to_visual(x as u16)
        };
        push_cell_decorations(
            out_rects,
            out_glyphs,
            &style,
            colors,
            fg_rgb,
            fg_alpha,
            fg_linear,
            pad_x + f32::from(vis_x) * cw,
            row_y,
            cell_cols,
            metrics,
            atlas,
            mask_inv,
            color_inv,
        );
    }

    // 4. Shaped & placed glyphs colored by their source logical cell.
    for &pg in &row_layout.glyphs {
        if pg.cached.width == 0 || pg.cached.height == 0 {
            continue;
        }
        let x = usize::from(pg.logical_col);
        if x >= cols {
            continue;
        }
        let cell = row.raws[x];
        let style = if cell.style_id() != 0 {
            row.styles.get(x).copied().unwrap_or_default()
        } else {
            Default::default()
        };
        let flags = style.flags;
        if (flags & style_flags::INVISIBLE) != 0 {
            continue;
        }
        let inverse = (flags & style_flags::INVERSE) != 0;
        let faint = (flags & style_flags::FAINT) != 0;
        let mut fg_rgb = row.cell_fg_rgb(x, &colors.palette).unwrap_or(default_fg);
        let bg_rgb = row.cell_bg_rgb(x, &colors.palette).unwrap_or(default_bg);
        if inverse {
            fg_rgb = bg_rgb;
        }
        if block_cursor_col.is_some_and(|cx| usize::from(cx) == x) {
            fg_rgb = default_bg;
        }
        let fg_alpha = if faint { 0.55 } else { 1.0 };
        let fg_linear = rgb_to_linear(fg_rgb, fg_alpha);

        let gx = (pad_x + pg.x_px).round();
        let gy = (row_y + metrics.baseline_px - pg.y_offset - pg.cached.top as f32).round();
        let (kind, inv) = match pg.cached.kind {
            AtlasKind::Mask => (0u32, mask_inv),
            AtlasKind::Color => (1u32, color_inv),
        };
        out_glyphs.push(GlyphInstance {
            pos: [gx, gy],
            size: [pg.width_px.round().max(1.0), pg.cached.height as f32],
            uv_min: [
                pg.cached.atlas_x as f32 * inv,
                pg.cached.atlas_y as f32 * inv,
            ],
            uv_max: [
                (pg.cached.atlas_x + pg.cached.width) as f32 * inv,
                (pg.cached.atlas_y + pg.cached.height) as f32 * inv,
            ],
            color: fg_linear,
            kind,
            _pad: [0; 3],
        });
    }
}

#[allow(clippy::too_many_arguments)]
fn push_cell_decorations(
    out_rects: &mut Vec<RectInstance>,
    out_glyphs: &mut Vec<GlyphInstance>,
    style: &nd7term::grid::Style,
    colors: &nd7term::render::RenderColors,
    fg_rgb: Rgb,
    fg_alpha: f32,
    fg_linear: [f32; 4],
    cell_x: f32,
    row_y: f32,
    cell_cols: u32,
    metrics: CellMetrics,
    atlas: &mut GlyphAtlas,
    mask_inv: f32,
    color_inv: f32,
) {
    let width = metrics.width_px * (cell_cols as f32);
    let flags = style.flags;
    let ul_kind = style.underline();
    if ul_kind != 0 {
        let ul_rgb = match style.underline_color {
            StyleColor::None => fg_rgb,
            StyleColor::Palette(idx) => colors.palette[usize::from(idx)],
            StyleColor::Rgb(r, g, b) => Rgb::new(r, g, b),
        };
        let ul_color = rgb_to_linear(ul_rgb, fg_alpha);
        push_underline(
            out_rects, out_glyphs, ul_kind, cell_x, row_y, cell_cols, metrics, ul_color, atlas,
            mask_inv, color_inv,
        );
    }
    if (flags & style_flags::STRIKETHROUGH) != 0 {
        push_rect(
            out_rects,
            cell_x,
            row_y + metrics.strikeout_pos_px,
            width,
            metrics.strikeout_thickness_px,
            fg_linear,
        );
    }
    if (flags & style_flags::OVERLINE) != 0 {
        push_rect(
            out_rects,
            cell_x,
            row_y,
            width,
            metrics.underline_thickness_px,
            fg_linear,
        );
    }
}

#[inline]
fn push_rect(out_rects: &mut Vec<RectInstance>, x: f32, y: f32, w: f32, h: f32, color: [f32; 4]) {
    if w <= 0.0 || h <= 0.0 {
        return;
    }
    out_rects.push(RectInstance {
        pos: [x, y],
        size: [w, h],
        color,
    });
}

#[allow(clippy::too_many_arguments)]
#[inline]
fn push_cached_glyph(
    out_glyphs: &mut Vec<GlyphInstance>,
    cached: CachedGlyph,
    cell_x: f32,
    row_y: f32,
    metrics: CellMetrics,
    color: [f32; 4],
    x_offset: f32,
    y_offset: f32,
    mask_inv: f32,
    color_inv: f32,
) {
    if cached.width == 0 || cached.height == 0 {
        return;
    }
    let gx = (cell_x + x_offset + cached.left as f32).round();
    let gy = (row_y + metrics.baseline_px - y_offset - cached.top as f32).round();
    let (kind, inv) = match cached.kind {
        AtlasKind::Mask => (0u32, mask_inv),
        AtlasKind::Color => (1u32, color_inv),
    };
    out_glyphs.push(GlyphInstance {
        pos: [gx, gy],
        size: [cached.width as f32, cached.height as f32],
        uv_min: [cached.atlas_x as f32 * inv, cached.atlas_y as f32 * inv],
        uv_max: [
            (cached.atlas_x + cached.width) as f32 * inv,
            (cached.atlas_y + cached.height) as f32 * inv,
        ],
        color,
        kind,
        _pad: [0; 3],
    });
}

#[allow(clippy::too_many_arguments)]
fn push_underline(
    out_rects: &mut Vec<RectInstance>,
    out_glyphs: &mut Vec<GlyphInstance>,
    kind: u8,
    x: f32,
    row_y: f32,
    cell_cols: u32,
    metrics: CellMetrics,
    color: [f32; 4],
    atlas: &mut GlyphAtlas,
    mask_inv: f32,
    color_inv: f32,
) {
    let w = metrics.width_px * (cell_cols as f32);
    let t = metrics.underline_thickness_px;
    let uy = row_y + metrics.underline_pos_px;
    match kind {
        // Double underline
        2 => {
            let gap = (t * 1.5).max(1.0);
            push_rect(out_rects, x, (uy - gap).max(row_y), w, t, color);
            push_rect(
                out_rects,
                x,
                (uy + gap * 0.5).min(row_y + metrics.height_px - t),
                w,
                t,
                color,
            );
        }
        // Smooth supersampled sinusoidal curly underline (cached once per cell geometry)
        3 => {
            let cached = crate::builtin::curly_underline_glyph(metrics, atlas);
            for i in 0..cell_cols {
                push_cached_glyph(
                    out_glyphs,
                    cached,
                    x + (i as f32) * metrics.width_px,
                    row_y,
                    metrics,
                    color,
                    0.0,
                    0.0,
                    mask_inv,
                    color_inv,
                );
            }
        }
        // Dotted underline
        4 => {
            let dot = (t * 1.5).max(1.0);
            let mut cx = x;
            while cx < x + w {
                push_rect(out_rects, cx, uy, dot.min(x + w - cx), t, color);
                cx += dot * 2.0;
            }
        }
        // Dashed underline
        5 => {
            let dash = (w * 0.35).max(t);
            push_rect(out_rects, x, uy, dash, t, color);
            push_rect(out_rects, x + w * 0.55, uy, dash.min(w * 0.45), t, color);
        }
        // Single underline (default)
        _ => {
            push_rect(out_rects, x, uy, w, t, color);
        }
    }
}

/// Precomputed sRGB u8 -> linear f32 lookup table (IEC 61966-2-1 transfer function).
/// Replaces per-cell `f32::powf(2.4)` calls in the hot frame-build loop.
const SRGB_TO_LINEAR: [f32; 256] = [
    0.0,
    0.000303527,
    0.000607054,
    0.000910581,
    0.001214108,
    0.001517635,
    0.001821162,
    0.0021246888,
    0.002428216,
    0.002731743,
    0.00303527,
    0.0033465356,
    0.003676507,
    0.004024717,
    0.004391442,
    0.0047769533,
    0.005181517,
    0.0056053917,
    0.0060488326,
    0.006512091,
    0.00699541,
    0.0074990317,
    0.008023192,
    0.008568125,
    0.009134057,
    0.009721218,
    0.010329823,
    0.010960094,
    0.011612245,
    0.012286487,
    0.012983031,
    0.013702081,
    0.014443844,
    0.015208514,
    0.015996292,
    0.016807375,
    0.017641952,
    0.018500218,
    0.019382361,
    0.020288562,
    0.02121901,
    0.022173883,
    0.023153365,
    0.02415763,
    0.025186857,
    0.026241222,
    0.027320892,
    0.028426038,
    0.029556833,
    0.03071344,
    0.03189603,
    0.033104762,
    0.034339808,
    0.035601314,
    0.036889445,
    0.038204364,
    0.039546236,
    0.0409152,
    0.04231141,
    0.043735027,
    0.045186203,
    0.046665084,
    0.048171822,
    0.049706563,
    0.051269468,
    0.052860655,
    0.05448028,
    0.056128494,
    0.057805434,
    0.05951124,
    0.06124607,
    0.06301004,
    0.06480328,
    0.06662595,
    0.06847818,
    0.07036011,
    0.07227186,
    0.07421358,
    0.07618539,
    0.07818743,
    0.08021983,
    0.082282715,
    0.084376216,
    0.086500466,
    0.088655606,
    0.09084173,
    0.09305898,
    0.095307484,
    0.09758736,
    0.09989874,
    0.10224175,
    0.10461649,
    0.10702311,
    0.10946172,
    0.111932434,
    0.11443538,
    0.11697067,
    0.119538434,
    0.1221388,
    0.12477184,
    0.1274377,
    0.13013649,
    0.13286833,
    0.13563335,
    0.13843162,
    0.1412633,
    0.14412849,
    0.14702728,
    0.1499598,
    0.15292616,
    0.15592647,
    0.15896086,
    0.1620294,
    0.16513222,
    0.1682694,
    0.1714411,
    0.17464739,
    0.17788841,
    0.18116423,
    0.18447499,
    0.18782076,
    0.19120167,
    0.19461781,
    0.1980693,
    0.20155624,
    0.2050787,
    0.20863685,
    0.21223073,
    0.21586053,
    0.21952623,
    0.22322798,
    0.22696589,
    0.23074007,
    0.23455065,
    0.23839766,
    0.2422812,
    0.2462014,
    0.25015837,
    0.25415218,
    0.2581829,
    0.26225072,
    0.26635566,
    0.27049786,
    0.27467737,
    0.27889434,
    0.2831488,
    0.2874409,
    0.2917707,
    0.29613832,
    0.30054384,
    0.30498737,
    0.30946895,
    0.31398875,
    0.31854683,
    0.32314324,
    0.32777813,
    0.33245158,
    0.33716366,
    0.34191445,
    0.3467041,
    0.3515327,
    0.35640025,
    0.36130688,
    0.3662527,
    0.37123778,
    0.37626222,
    0.3813261,
    0.38642952,
    0.39157256,
    0.3967553,
    0.40197787,
    0.4072403,
    0.4125427,
    0.41788515,
    0.42326775,
    0.42869055,
    0.4341537,
    0.43965724,
    0.44520125,
    0.45078585,
    0.4564111,
    0.46207705,
    0.46778384,
    0.47353154,
    0.47932023,
    0.48514998,
    0.4910209,
    0.49693304,
    0.5028866,
    0.50888145,
    0.5149178,
    0.5209957,
    0.5271152,
    0.5332765,
    0.5394796,
    0.5457246,
    0.5520115,
    0.5583405,
    0.56471163,
    0.5711249,
    0.5775805,
    0.5840785,
    0.5906189,
    0.5972019,
    0.6038274,
    0.6104956,
    0.61720663,
    0.62396044,
    0.6307572,
    0.63759696,
    0.64447975,
    0.6514057,
    0.65837485,
    0.66538733,
    0.6724432,
    0.67954254,
    0.68668544,
    0.6938719,
    0.701102,
    0.70837593,
    0.71569365,
    0.72305524,
    0.7304609,
    0.73791057,
    0.74540436,
    0.7529423,
    0.76052463,
    0.7681513,
    0.77582234,
    0.7835379,
    0.79129803,
    0.79910284,
    0.80695236,
    0.8148467,
    0.82278585,
    0.83076996,
    0.8387991,
    0.8468733,
    0.8549927,
    0.8631573,
    0.8713672,
    0.87962234,
    0.8879232,
    0.8962694,
    0.90466136,
    0.9130987,
    0.92158204,
    0.9301109,
    0.9386859,
    0.9473066,
    0.9559735,
    0.9646863,
    0.9734455,
    0.9822506,
    0.9911022,
    1.0,
];

/// Convert 8-bit sRGB channel to linear `[0.0, 1.0]` for sRGB render targets.
#[inline]
pub fn srgb_channel_to_linear(c: u8) -> f32 {
    SRGB_TO_LINEAR[usize::from(c)]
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

    #[test]
    fn rtl_cursor_and_selection_map_to_visual_columns() {
        let mut term = Terminal::new(Config::new(20, 4));
        // Logical cols 0='ا', 1='د', 2='ر', cursor parked at logical col 0 (`\x1b[1;1H`).
        term.feed("\u{627}\u{62F}\u{631}\x1b[1;1H".as_bytes());
        // Select logical cols 0..=1 ("اد").
        assert!(term.set_selection(Selection::new(
            ScreenPoint::new(0, 0),
            ScreenPoint::new(0, 1),
            false,
        )));

        let mut render_state = RenderState::new();
        render_state.update(&mut term);

        let mut fonts = FontEngine::new(13.0, 2.0, None);
        let mut atlas = GlyphAtlas::new();
        let mut scene = Scene::new();
        let padding = (16.0, 16.0);
        let cw = fonts.metrics().width_px;
        scene.build(&render_state, &mut fonts, &mut atlas, true, padding);

        // Logical col 0 ('ا') sits at visual col 2 (rightmost of the 3-cell RTL run).
        let cc = cursor_cell(&render_state, fonts.metrics(), padding).expect("cursor");
        assert_eq!(cc.col, 2);
        assert_eq!(cc.x_px, padding.0 + 2.0 * cw);

        // Logical cols 0..=1 occupy visual cols 1..=2.
        let sel_rect = scene
            .rects
            .iter()
            .find(|r| r.color == SELECTION_BG)
            .expect("selection rect");
        assert_eq!(sel_rect.pos[0], padding.0 + cw);
        assert_eq!(sel_rect.size[0], 2.0 * cw);

        // Visual-to-logical inverse maps visual 0 -> logical 2, visual 2 -> logical 0.
        assert_eq!(scene.visual_to_logical(0, 0), 2);
        assert_eq!(scene.visual_to_logical(0, 1), 1);
        assert_eq!(scene.visual_to_logical(0, 2), 0);
        assert_eq!(scene.visual_to_logical(0, 3), 3);
    }

    #[test]
    fn digits_inside_arabic_stay_ltr_and_soft_wrap_reorders_per_row() {
        // 1. Arabic-Indic and Western digits inside Arabic keep LTR order (level 2).
        for sample in [
            "\u{627}\u{644}\u{633}\u{639}\u{631} \u{662}\u{665}\u{660} \u{62C}\u{646}\u{64A}\u{647}",
            "\u{627}\u{644}\u{633}\u{639}\u{631} 250 \u{62C}\u{646}\u{64A}\u{647}",
        ] {
            let mut term = Terminal::new(Config::new(24, 2));
            term.feed(sample.as_bytes());
            let mut rs = RenderState::new();
            rs.update(&mut term);
            let rows = rs.row_data();
            let bidi = row_bidi_map(rows, 0, 24);
            // Logical cols 6, 7, 8 are the three digits ('2', '5', '0').
            let v6 = bidi.logical_to_visual(6);
            let v7 = bidi.logical_to_visual(7);
            let v8 = bidi.logical_to_visual(8);
            assert_eq!(
                (v7, v8),
                (v6 + 1, v6 + 2),
                "digits must stay LTR in {sample}"
            );
            // Logical col 0 ('ا' of السعر) sits to the right of the digits.
            assert!(bidi.logical_to_visual(0) > v8);
            // Logical col 10 ('ج' of جنيه) sits to the left of the digits.
            assert!(bidi.logical_to_visual(10) < v6);
        }

        // 2. Soft-wrapped mixed paragraph: row 0 ends inside an Arabic run and wraps
        //    onto row 1 with digits; both rows must reorder independently per line.
        let mut term = Terminal::new(Config::new(16, 3));
        term.feed("hello \u{627}\u{62F}\u{631}\u{627}\u{62F}\u{631}\u{627}\u{62F}\u{631}\u{627}250 \u{62C}\u{646}\u{64A}\u{647}".as_bytes());
        let mut rs = RenderState::new();
        rs.update(&mut term);
        let rows = rs.row_data();
        assert!(rows[0].raw.wrap(), "row 0 should soft-wrap");
        assert!(
            rows[1].raw.wrap_continuation(),
            "row 1 should continue row 0"
        );

        let b0 = row_bidi_map(rows, 0, 16);
        // Row 0: "hello " stays at 0..6, Arabic tail 6..16 reverses.
        assert_eq!(b0.logical_to_visual(0), 0);
        assert_eq!(b0.logical_to_visual(6), 15);
        assert_eq!(b0.logical_to_visual(15), 6);

        let b1 = row_bidi_map(rows, 1, 16);
        // Row 1: "250 جنيه" starts with digits at logical 0..3 followed by RTL " جنيه"
        // inside an RTL context inherited across the soft-wrap boundary.
        let d0 = b1.logical_to_visual(0);
        let d1 = b1.logical_to_visual(1);
        let d2 = b1.logical_to_visual(2);
        assert_eq!((d1, d2), (d0 + 1, d0 + 2), "wrapped digits stay LTR");
        assert!(
            b1.logical_to_visual(4) < d0,
            "Arabic word sits left of wrapped digits"
        );
    }

    #[test]
    fn incremental_row_cache_matches_fresh_scene_bit_for_bit() {
        let mut term = Terminal::new(Config::new(20, 6));
        term.feed(
            "row0 ascii\r\n\
             \u{645}\u{631}\u{62D}\u{628}\u{627} \u{628}\u{627}\u{644}\u{639}\u{627}\u{644}\u{645}\r\n\
             hello \u{627}\u{62F}\u{631}\u{627}\u{62F}\u{631}\u{627}\u{62F}\u{631}\u{627}250 \u{62C}\u{646}\u{64A}\u{647}\r\n\
             row4 tail"
                .as_bytes(),
        );

        let mut rs = RenderState::new();
        let mut fonts = FontEngine::new(13.0, 2.0, None);
        let mut atlas = GlyphAtlas::new();
        let mut inc_scene = Scene::new();
        let padding = (16.0, 16.0);

        let assert_matches_fresh = |rs: &RenderState,
                                    fonts: &mut FontEngine,
                                    atlas: &mut GlyphAtlas,
                                    inc: &mut Scene,
                                    focused: bool,
                                    label: &str| {
            inc.build(rs, fonts, atlas, focused, padding);
            let mut fresh = Scene::new();
            fresh.build(rs, fonts, atlas, focused, padding);
            assert_eq!(
                bytemuck::cast_slice::<RectInstance, u8>(&inc.rects),
                bytemuck::cast_slice::<RectInstance, u8>(&fresh.rects),
                "rects mismatch on {label}"
            );
            assert_eq!(
                bytemuck::cast_slice::<GlyphInstance, u8>(&inc.glyphs),
                bytemuck::cast_slice::<GlyphInstance, u8>(&fresh.glyphs),
                "glyphs mismatch on {label}"
            );
        };

        // 1. Initial full frame.
        rs.update(&mut term);
        assert_matches_fresh(&rs, &mut fonts, &mut atlas, &mut inc_scene, true, "initial");
        rs.clean();

        // 2. Unchanged forced rebuild.
        rs.update(&mut term);
        assert_matches_fresh(
            &rs,
            &mut fonts,
            &mut atlas,
            &mut inc_scene,
            true,
            "unchanged",
        );
        rs.clean();

        // 3. Edit 1 ASCII row.
        term.feed(b"\x1b[1;1HROW0 edited");
        rs.update(&mut term);
        assert_matches_fresh(
            &rs,
            &mut fonts,
            &mut atlas,
            &mut inc_scene,
            true,
            "one-line ascii",
        );
        rs.clean();

        // 4. Move block cursor onto an Arabic cell and then off it.
        term.feed(b"\x1b[2;3H");
        rs.update(&mut term);
        assert_matches_fresh(
            &rs,
            &mut fonts,
            &mut atlas,
            &mut inc_scene,
            true,
            "cursor on arabic",
        );
        rs.clean();

        term.feed(b"\x1b[5;2H");
        rs.update(&mut term);
        assert_matches_fresh(
            &rs,
            &mut fonts,
            &mut atlas,
            &mut inc_scene,
            true,
            "cursor moved off",
        );
        rs.clean();

        // 5. Toggle focus (Block <-> BlockHollow).
        assert_matches_fresh(
            &rs,
            &mut fonts,
            &mut atlas,
            &mut inc_scene,
            false,
            "unfocused",
        );
        assert_matches_fresh(
            &rs,
            &mut fonts,
            &mut atlas,
            &mut inc_scene,
            true,
            "refocused",
        );

        // 6. Change selection across an RTL row.
        assert!(term.set_selection(Selection::new(
            ScreenPoint::new(1, 0),
            ScreenPoint::new(1, 4),
            false,
        )));
        rs.update(&mut term);
        assert_matches_fresh(
            &rs,
            &mut fonts,
            &mut atlas,
            &mut inc_scene,
            true,
            "rtl selection",
        );
        rs.clean();

        // 7. Edit inside the soft-wrapped paragraph (row 2/3).
        term.feed("\x1b[3;1HHELLO".as_bytes());
        rs.update(&mut term);
        assert_matches_fresh(
            &rs,
            &mut fonts,
            &mut atlas,
            &mut inc_scene,
            true,
            "wrapped edit",
        );
        rs.clean();
    }

    #[test]
    fn srgb_lut_matches_powf_formula() {
        for c in 0u8..=255 {
            let s = f32::from(c) / 255.0;
            let expected = if s <= 0.04045 {
                s / 12.92
            } else {
                ((s + 0.055) / 1.055).powf(2.4)
            };
            let actual = srgb_channel_to_linear(c);
            assert!(
                (actual - expected).abs() <= 1e-6,
                "sRGB LUT mismatch at {c}: actual={actual} expected={expected}"
            );
        }
    }
}
