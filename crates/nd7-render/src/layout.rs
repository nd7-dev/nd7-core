//! Paragraph UAX #9 bidi reordering and per-row shaping pipeline.
//!
//! Soft-wrapped rows are grouped into logical paragraphs via `PackedRow::wrap`
//! and `PackedRow::wrap_continuation`, analyzed with an explicit LTR base level
//! (`unicode-bidi`), itemized by script/style/font, and shaped through
//! [`FontEngine`] (which delegates to the isolated [`crate::shaper`] boundary).
//! Plain ASCII / built-in-only paragraphs bypass bidi and shaping completely.

use std::collections::HashMap;
use std::hash::{BuildHasherDefault, Hasher};
use std::ops::Range;

use nd7term::grid::{CellWide, style_flags};
use nd7term::render::RenderRow;
use unicode_bidi::{BidiClass, BidiDataSource, BidiInfo, HardcodedBidiData, Level};
use unicode_script::{Script, UnicodeScript};

/// Fast `BidiDataSource` with an O(1) ASCII LUT and inline fast paths for
/// Arabic, Hebrew, and CJK before falling back to `HardcodedBidiData`.
/// Exhaustively verified against `HardcodedBidiData` for all 1,112,064 Unicode
/// scalar values in unit tests.
struct FastBidiData;

const ASCII_BIDI_CLASS: [BidiClass; 128] = {
    use BidiClass::*;
    [
        // 0x00..0x0F
        BN, BN, BN, BN, BN, BN, BN, BN, BN, S, B, S, WS, B, BN, BN, // 0x10..0x1F
        BN, BN, BN, BN, BN, BN, BN, BN, BN, BN, BN, BN, B, B, B, S,
        // 0x20..0x2F: ' ' ! " # $ % & ' ( ) * + , - . /
        WS, ON, ON, ET, ET, ET, ON, ON, ON, ON, ON, ES, CS, ES, CS, CS,
        // 0x30..0x3F: 0-9 : ; < = > ?
        EN, EN, EN, EN, EN, EN, EN, EN, EN, EN, CS, ON, ON, ON, ON, ON,
        // 0x40..0x4F: @ A-O
        ON, L, L, L, L, L, L, L, L, L, L, L, L, L, L, L, // 0x50..0x5F: P-Z [ \ ] ^ _
        L, L, L, L, L, L, L, L, L, L, L, ON, ON, ON, ON, ON, // 0x60..0x6F: ` a-o
        ON, L, L, L, L, L, L, L, L, L, L, L, L, L, L, L, // 0x70..0x7F: p-z { | } ~ DEL
        L, L, L, L, L, L, L, L, L, L, L, ON, ON, ON, ON, BN,
    ]
};

impl BidiDataSource for FastBidiData {
    #[inline]
    fn bidi_class(&self, c: char) -> BidiClass {
        let cp = c as u32;
        if cp < 128 {
            return ASCII_BIDI_CLASS[cp as usize];
        }
        match cp {
            // Arabic letters (U+0620..=U+064A) and Arabic harakat (U+064B..=U+065F).
            0x0620..=0x064A => BidiClass::AL,
            0x064B..=0x065F => BidiClass::NSM,
            0x0660..=0x0669 => BidiClass::AN,
            // Hebrew letters (U+05D0..=U+05EA) and niqqud (U+0591..=U+05BD).
            0x05D0..=0x05EA => BidiClass::R,
            0x0591..=0x05BD => BidiClass::NSM,
            // CJK Unified Ideographs & Kana (pure LTR).
            0x4E00..=0x9FFF | 0x3041..=0x3096 | 0x30A1..=0x30FA => BidiClass::L,
            _ => HardcodedBidiData.bidi_class(c),
        }
    }
}

/// Conservative O(1) check for whether `ch` could introduce an RTL level or
/// explicit bidi formatting state under an LTR base level. Exhaustively
/// verified against `HardcodedBidiData` for all Unicode scalar values.
#[inline]
fn is_rtl_or_bidi_ctrl(ch: char) -> bool {
    let cp = ch as u32;
    if cp < 0x0590 {
        return false;
    }
    matches!(
        cp,
        0x0590..=0x08FF
            | 0x200F
            | 0x202A..=0x202E
            | 0x2066..=0x2069
            | 0xFB1D..=0xFDFF
            | 0xFE70..=0xFEFF
            | 0x10800..=0x10FFF
            | 0x1E800..=0x1EFFF
    )
}

use crate::atlas::{CachedGlyph, GlyphAtlas};
use crate::builtin;
use crate::font::{CellMetrics, FontEngine, FontStyle, is_nerd_font_codepoint};
use crate::shaper::{Direction, ShapedGlyph};

/// Invisible Unicode space codepoints (ASCII space, NBSP `U+00A0`,
/// fixed-width spaces `U+2000..=U+200A`, narrow NBSP `U+202F`, medium
/// mathematical space `U+205F`, and ideographic space `U+3000`). Treated as
/// blank cells (matching Ghostty and Kitty) so they never trigger unnecessary
/// fallback font lookups or break shaping runs.
#[inline]
pub(crate) const fn is_blank_space(cp: u32) -> bool {
    matches!(
        cp,
        0x0020 | 0x00A0 | 0x2000..=0x200A | 0x202F | 0x205F | 0x3000
    )
}

/// Maximum cached shaped runs before the cache is cleared.
const MAX_CACHED_RUNS: usize = 4096;

/// Pass-through hasher for pre-hashed `u64` cache keys (avoids SipHash on hot lookups).
#[derive(Default)]
struct IdentityU64Hasher(u64);

impl Hasher for IdentityU64Hasher {
    #[inline]
    fn finish(&self) -> u64 {
        self.0
    }

    #[inline]
    fn write(&mut self, _bytes: &[u8]) {
        unreachable!("IdentityU64Hasher only hashes precomputed u64 keys");
    }

    #[inline]
    fn write_u64(&mut self, i: u64) {
        self.0 = i;
    }
}

type FastU64Map<V> = HashMap<u64, V, BuildHasherDefault<IdentityU64Hasher>>;

/// ASCII punctuation bytes that commonly participate in programming font
/// ligatures (`->`, `!=`, `===`, `<=`, `>=`, `=>`, `::`, `//`, `|>`, `&&`, etc.).
#[inline]
pub(crate) const fn is_ligature_ascii(cp: u32) -> bool {
    if cp >= 0x80 {
        return false;
    }
    matches!(
        cp as u8,
        b'!' | b'#'
            | b'$'
            | b'%'
            | b'&'
            | b'*'
            | b'+'
            | b'-'
            | b'.'
            | b'/'
            | b':'
            | b';'
            | b'<'
            | b'='
            | b'>'
            | b'?'
            | b'@'
            | b'\\'
            | b'^'
            | b'_'
            | b'|'
            | b'~'
    )
}

/// Returns `true` when `bytes` contains at least two adjacent ASCII
/// ligature-candidate characters, so plain ASCII runs without operator pairs
/// can stay on the O(1) per-cell ASCII fast path.
#[inline]
pub(crate) fn has_ascii_ligature_pair_bytes(bytes: &[u8]) -> bool {
    let mut prev = false;
    for &b in bytes {
        let cur = is_ligature_ascii(u32::from(b));
        if prev && cur {
            return true;
        }
        prev = cur;
    }
    false
}

/// Fast 64-bit FNV-1a hash for shaped-run cache keys (verified with exact equality on hit).
#[inline]
#[allow(clippy::too_many_arguments)]
fn hash_run_key(
    font_idx: u16,
    script_tag: &str,
    direction: Direction,
    synth_bold: bool,
    enable_ligatures: bool,
    cell_width: u8,
    cell_count: u16,
    text: &str,
) -> u64 {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    let mix = |h: &mut u64, v: u64| {
        *h ^= v;
        *h = h.wrapping_mul(0x0000_0100_0000_01b3);
    };
    let meta = u64::from(font_idx)
        | (u64::from(direction as u8) << 16)
        | (u64::from(synth_bold) << 17)
        | (u64::from(enable_ligatures) << 18)
        | (u64::from(cell_width) << 19)
        | (u64::from(cell_count) << 24);
    mix(&mut h, meta);
    for &b in script_tag.as_bytes() {
        mix(&mut h, u64::from(b));
    }
    for &b in text.as_bytes() {
        mix(&mut h, u64::from(b));
    }
    h
}

/// Logical <-> visual column map for one viewport row.
///
/// Empty vectors represent the identity mapping (used for plain ASCII rows and
/// any row where bidi reordering leaves every column in place).
#[derive(Debug, Clone, Default)]
pub(crate) struct RowBidiMap {
    logical_to_visual: Vec<u16>,
    visual_to_logical: Vec<u16>,
    visual_is_rtl: Vec<bool>,
}

impl RowBidiMap {
    #[inline]
    pub(crate) fn identity() -> Self {
        Self::default()
    }

    #[inline]
    pub(crate) fn clear_to_identity(&mut self) {
        self.logical_to_visual.clear();
        self.visual_to_logical.clear();
        self.visual_is_rtl.clear();
    }

    #[inline]
    pub(crate) fn is_identity(&self) -> bool {
        self.logical_to_visual.is_empty()
    }

    #[inline]
    pub(crate) fn logical_to_visual(&self, logical_col: u16) -> u16 {
        self.logical_to_visual
            .get(usize::from(logical_col))
            .copied()
            .unwrap_or(logical_col)
    }

    #[inline]
    pub(crate) fn visual_to_logical(&self, visual_col: u16) -> u16 {
        self.visual_to_logical
            .get(usize::from(visual_col))
            .copied()
            .unwrap_or(visual_col)
    }

    #[inline]
    pub(crate) fn visual_is_rtl(&self, visual_col: u16) -> bool {
        self.visual_is_rtl
            .get(usize::from(visual_col))
            .copied()
            .unwrap_or(false)
    }
}

/// One rasterized glyph placed onto a row's pixel grid, ready for `Scene`.
#[derive(Debug, Clone, Copy)]
pub(crate) struct PlacedGlyph {
    pub cached: CachedGlyph,
    /// Logical column of the source cell that supplies foreground color/visibility.
    pub logical_col: u16,
    /// Left edge of the glyph quad relative to `padding.0` (physical pixels).
    pub x_px: f32,
    /// Rendered quad width in physical pixels (differs from `cached.width` only
    /// when a medial cursive Arabic glyph stretches to meet cell boundaries).
    pub width_px: f32,
    /// Vertical offset above baseline in physical pixels.
    pub y_offset: f32,
}

/// Layout output for a single non-fast viewport row.
#[derive(Debug, Default)]
pub(crate) struct RowLayout {
    pub bidi: RowBidiMap,
    pub glyphs: Vec<PlacedGlyph>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum CellKind {
    Empty,
    Space,
    Builtin(u32),
    Text,
}

#[derive(Debug, Clone, Copy)]
struct LogicalCell {
    logical_col: u16,
    width: u8,
    byte_start: usize,
    byte_end: usize,
    style: FontStyle,
    style_id: u16,
    kind: CellKind,
    wide: bool,
}

/// One cached, already-rasterized glyph positioned relative to its item's
/// visual span left (`vis_min * cw`).
#[derive(Debug, Clone, Copy)]
struct CachedPlacedGlyph {
    cached: CachedGlyph,
    /// Index into `item_cells` that supplies the glyph's logical source column.
    cell_idx: u16,
    /// X offset from `span_left` in physical pixels (already includes `cached.left`).
    x_off_px: f32,
    width_px: f32,
    y_offset: f32,
}

#[derive(Debug)]
struct CachedRun {
    font_idx: u16,
    script_tag: &'static str,
    direction: Direction,
    synth_bold: bool,
    enable_ligatures: bool,
    cell_width: u8,
    cell_count: u16,
    text: String,
    glyphs: Vec<CachedPlacedGlyph>,
}

#[derive(Debug, Clone, Copy)]
struct CellAnalysis {
    script: Script,
    probe: char,
    emoji: bool,
}

/// Reusable per-frame layout scratch buffers and rasterized shaped-run cache.
#[derive(Default)]
pub(crate) struct LayoutEngine {
    para_text: String,
    para_cells: Vec<LogicalCell>,
    row_ranges: Vec<(Range<usize>, Range<usize>)>,
    scratch_run_spans: Vec<(Range<usize>, bool, u16)>,
    scratch_items: Vec<RunItem>,
    scratch_cell_info: Vec<CellAnalysis>,
    scratch_shaped: Vec<ShapedGlyph>,
    cache_generation: (u16, u64),
    cache_atlas_gen: (u64, u64),
    run_cache: FastU64Map<CachedRun>,
}

impl LayoutEngine {
    pub(crate) fn new() -> Self {
        Self {
            para_text: String::with_capacity(512),
            para_cells: Vec::with_capacity(256),
            row_ranges: Vec::with_capacity(8),
            scratch_run_spans: Vec::with_capacity(16),
            scratch_items: Vec::with_capacity(32),
            scratch_cell_info: Vec::with_capacity(256),
            scratch_shaped: Vec::with_capacity(128),
            cache_generation: (0, 0),
            cache_atlas_gen: (0, 0),
            run_cache: FastU64Map::with_capacity_and_hasher(256, Default::default()),
        }
    }

    /// Lay out a soft-wrapped paragraph `rows[para_range]` into `out_rows`
    /// (one [`RowLayout`] per row in `para_range`).
    ///
    /// Caller must ensure `para_range` is non-empty and not on the ASCII fast path.
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn layout_paragraph(
        &mut self,
        rows: &[RenderRow],
        para_range: Range<usize>,
        cols: usize,
        enable_ligatures: bool,
        block_cursor_row_col: Option<(usize, u16)>,
        fonts: &mut FontEngine,
        atlas: &mut GlyphAtlas,
        out_rows: &mut [RowLayout],
    ) {
        let atlas_gen = (
            atlas.mask_atlas().generation(),
            atlas.color_atlas().generation(),
        );
        let font_key = (fonts.engine_id(), fonts.cache_generation());
        if self.cache_generation != font_key || self.cache_atlas_gen != atlas_gen {
            self.run_cache.clear();
            self.cache_generation = font_key;
            self.cache_atlas_gen = atlas_gen;
        }

        let metrics = fonts.metrics();
        let has_rtl_or_bidi = self.build_paragraph_buffer(&rows[para_range.clone()], cols);

        if self.para_text.is_empty() {
            for slot in out_rows.iter_mut() {
                slot.bidi.clear_to_identity();
                slot.glyphs.clear();
            }
            return;
        }

        // Move scratch buffers into locals so `bidi_info` can borrow `para_text`
        // while `self.shape_visual_run` borrows `&mut self` for `run_cache`.
        let para_text = std::mem::take(&mut self.para_text);
        let para_cells = std::mem::take(&mut self.para_cells);
        let row_ranges = std::mem::take(&mut self.row_ranges);
        let mut run_spans = std::mem::take(&mut self.scratch_run_spans);

        if !has_rtl_or_bidi {
            // Paragraph contains no RTL characters or explicit bidi controls:
            // under explicit LTR base level, UAX #9 produces identity visual order
            // with a single LTR visual run per row. Skip `BidiInfo` entirely.
            for (local_idx, (byte_range, cell_range)) in row_ranges.iter().enumerate() {
                let row_cells = &para_cells[cell_range.clone()];
                let slot = &mut out_rows[local_idx];
                slot.glyphs.clear();
                slot.bidi.clear_to_identity();

                if row_cells.is_empty() || byte_range.is_empty() {
                    continue;
                }

                let row_cursor_col = block_cursor_row_col
                    .filter(|&(r, _)| r == para_range.start + local_idx)
                    .map(|(_, c)| c);
                self.shape_visual_run(
                    &para_text,
                    row_cells,
                    false,
                    enable_ligatures,
                    row_cursor_col,
                    &slot.bidi,
                    metrics,
                    fonts,
                    atlas,
                    &mut slot.glyphs,
                );
            }

            self.para_text = para_text;
            self.para_cells = para_cells;
            self.row_ranges = row_ranges;
            self.scratch_run_spans = run_spans;
            return;
        }

        let bidi_info =
            BidiInfo::new_with_data_source(&FastBidiData, &para_text, Some(Level::ltr()));
        let para_info = &bidi_info.paragraphs[0];

        for (local_idx, (byte_range, cell_range)) in row_ranges.iter().enumerate() {
            let row = &rows[para_range.start + local_idx];
            let row_cols = cols.min(row.raws.len());
            let row_cells = &para_cells[cell_range.clone()];
            let slot = &mut out_rows[local_idx];
            slot.glyphs.clear();

            if row_cells.is_empty() || byte_range.is_empty() {
                slot.bidi.clear_to_identity();
                continue;
            }

            let (levels, vruns) = bidi_info.visual_runs(para_info, byte_range.clone());
            // Reuse `slot.bidi`'s existing allocations in place.
            slot.bidi.logical_to_visual.clear();
            slot.bidi.visual_to_logical.clear();
            slot.bidi.visual_is_rtl.clear();
            slot.bidi.logical_to_visual.reserve(row_cols);
            slot.bidi.visual_to_logical.reserve(row_cols);
            slot.bidi.visual_is_rtl.resize(row_cols, false);
            for c in 0..row_cols {
                slot.bidi.logical_to_visual.push(c as u16);
                slot.bidi.visual_to_logical.push(c as u16);
            }

            let mut any_reordered = false;
            let mut any_rtl = false;
            let mut vis_col = 0u16;
            run_spans.clear();

            for vrun in &vruns {
                let c_start = row_cells.partition_point(|c| c.byte_start < vrun.start);
                let c_end = row_cells.partition_point(|c| c.byte_start < vrun.end);
                if c_start >= c_end {
                    continue;
                }
                let rtl = levels[vrun.start].is_rtl();
                let run_vis_start = vis_col;
                if rtl {
                    any_rtl = true;
                    for cell in row_cells[c_start..c_end].iter().rev() {
                        for w in 0..u16::from(cell.width) {
                            let lc = cell.logical_col + w;
                            let vc = vis_col + w;
                            if usize::from(lc) < row_cols && usize::from(vc) < row_cols {
                                slot.bidi.logical_to_visual[usize::from(lc)] = vc;
                                slot.bidi.visual_to_logical[usize::from(vc)] = lc;
                                slot.bidi.visual_is_rtl[usize::from(vc)] = true;
                                if lc != vc {
                                    any_reordered = true;
                                }
                            }
                        }
                        vis_col += u16::from(cell.width);
                    }
                } else {
                    for cell in &row_cells[c_start..c_end] {
                        for w in 0..u16::from(cell.width) {
                            let lc = cell.logical_col + w;
                            let vc = vis_col + w;
                            if usize::from(lc) < row_cols && usize::from(vc) < row_cols {
                                slot.bidi.logical_to_visual[usize::from(lc)] = vc;
                                slot.bidi.visual_to_logical[usize::from(vc)] = lc;
                                if lc != vc {
                                    any_reordered = true;
                                }
                            }
                        }
                        vis_col += u16::from(cell.width);
                    }
                }
                run_spans.push((c_start..c_end, rtl, run_vis_start));
            }

            if !any_reordered && !any_rtl {
                slot.bidi.clear_to_identity();
            }

            let row_cursor_col = block_cursor_row_col
                .filter(|&(r, _)| r == para_range.start + local_idx)
                .map(|(_, c)| c);
            // Itemize and shape each visual run left to right.
            for (c_range, rtl, _run_vis_start) in &run_spans {
                self.shape_visual_run(
                    &para_text,
                    &row_cells[c_range.clone()],
                    *rtl,
                    enable_ligatures,
                    row_cursor_col,
                    &slot.bidi,
                    metrics,
                    fonts,
                    atlas,
                    &mut slot.glyphs,
                );
            }
        }

        // Return reusable buffers to `self`.
        self.para_text = para_text;
        self.para_cells = para_cells;
        self.row_ranges = row_ranges;
        self.scratch_run_spans = run_spans;
    }

    fn build_paragraph_buffer(&mut self, para_rows: &[RenderRow], cols: usize) -> bool {
        self.para_text.clear();
        self.para_cells.clear();
        self.row_ranges.clear();
        let mut has_rtl_or_bidi = false;

        for row in para_rows {
            let row_cols = cols.min(row.raws.len());
            let row_byte_start = self.para_text.len();
            let row_cell_start = self.para_cells.len();

            for x in 0..row_cols {
                let cell = row.raws[x];
                let wide = cell.wide();
                if wide == CellWide::SpacerTail {
                    continue;
                }
                let cell_width: u8 = if wide == CellWide::Wide { 2 } else { 1 };
                let byte_start = self.para_text.len();

                let style = if cell.style_id() != 0 {
                    let s = row.styles.get(x).copied().unwrap_or_default();
                    FontStyle::from_flags(
                        (s.flags & style_flags::BOLD) != 0,
                        (s.flags & style_flags::ITALIC) != 0,
                    )
                } else {
                    FontStyle::Regular
                };

                let tag = cell.content_tag();
                let cp = cell.cp();
                let kind = if wide == CellWide::SpacerHead || tag >= 2 || cp == 0 {
                    self.para_text.push(' ');
                    CellKind::Empty
                } else if tag == 0 && is_blank_space(cp) {
                    self.para_text.push(' ');
                    CellKind::Space
                } else if tag == 0 && builtin::is_builtin(cp) {
                    self.para_text.push(char::from_u32(cp).unwrap_or(' '));
                    CellKind::Builtin(cp)
                } else {
                    let base = char::from_u32(cp).map(sanitize_bidi_char).unwrap_or(' ');
                    if is_rtl_or_bidi_ctrl(base) {
                        has_rtl_or_bidi = true;
                    }
                    self.para_text.push(base);
                    if tag == 1
                        && let Some(suffix) = row.graphemes.get(x)
                    {
                        for &scp in suffix {
                            if let Some(ch) = char::from_u32(scp) {
                                let s = sanitize_bidi_char(ch);
                                if is_rtl_or_bidi_ctrl(s) {
                                    has_rtl_or_bidi = true;
                                }
                                self.para_text.push(s);
                            }
                        }
                    }
                    CellKind::Text
                };

                let byte_end = self.para_text.len();
                self.para_cells.push(LogicalCell {
                    logical_col: x as u16,
                    width: cell_width,
                    byte_start,
                    byte_end,
                    style,
                    style_id: cell.style_id(),
                    kind,
                    wide: wide == CellWide::Wide,
                });
            }

            self.row_ranges.push((
                row_byte_start..self.para_text.len(),
                row_cell_start..self.para_cells.len(),
            ));
        }
        has_rtl_or_bidi
    }

    #[allow(clippy::too_many_arguments)]
    fn shape_visual_run(
        &mut self,
        para_text: &str,
        run_cells: &[LogicalCell],
        rtl: bool,
        enable_ligatures: bool,
        block_cursor_col: Option<u16>,
        bidi: &RowBidiMap,
        metrics: CellMetrics,
        fonts: &mut FontEngine,
        atlas: &mut GlyphAtlas,
        out_glyphs: &mut Vec<PlacedGlyph>,
    ) {
        let mut items = std::mem::take(&mut self.scratch_items);
        let mut cell_info = std::mem::take(&mut self.scratch_cell_info);
        items.clear();
        cell_info.clear();
        cell_info.reserve(run_cells.len());

        // Single pass per cell: compute strong script, font probe char, and emoji flag
        // once, attaching Common/Inherited/Unknown characters to their neighbor's script.
        let mut prev_script: Option<Script> = None;
        for cell in run_cells {
            if cell.kind != CellKind::Text {
                cell_info.push(CellAnalysis {
                    script: Script::Common,
                    probe: ' ',
                    emoji: false,
                });
                continue;
            }
            let (strong, probe, emoji) = analyze_cell(&para_text[cell.byte_start..cell.byte_end]);
            let script = match strong {
                Some(s) => {
                    prev_script = Some(s);
                    s
                }
                None => prev_script.unwrap_or(Script::Common),
            };
            cell_info.push(CellAnalysis {
                script,
                probe,
                emoji,
            });
        }
        // Back-fill leading Common/Inherited cells from the first strong script after them.
        let mut next_script: Option<Script> = None;
        for (i, cell) in run_cells.iter().enumerate().rev() {
            if cell.kind != CellKind::Text {
                next_script = None;
                continue;
            }
            if cell_info[i].script != Script::Common {
                next_script = Some(cell_info[i].script);
            } else if let Some(ns) = next_script {
                cell_info[i].script = ns;
            } else {
                cell_info[i].script = Script::Latin;
            }
        }

        // Partition `run_cells` into maximal items of uniform kind/style/script/font.
        let mut idx = 0usize;
        while idx < run_cells.len() {
            let cell = run_cells[idx];
            match cell.kind {
                CellKind::Empty | CellKind::Space => {
                    idx += 1;
                }
                CellKind::Builtin(cp) => {
                    items.push(RunItem::Builtin {
                        logical_col: cell.logical_col,
                        cp,
                    });
                    idx += 1;
                }
                CellKind::Text => {
                    let style = cell.style;
                    let style_id = cell.style_id;
                    let info = cell_info[idx];
                    let script = info.script;
                    let emoji = info.emoji;
                    let probe = info.probe;
                    let break_on_style_or_cursor =
                        !rtl && script != Script::Arabic && script != Script::Devanagari;
                    let starts_on_cursor =
                        break_on_style_or_cursor && block_cursor_col == Some(cell.logical_col);

                    let Some((font_idx, synth_bold)) =
                        fonts.select_font_for_char(probe, style, emoji)
                    else {
                        idx += 1;
                        continue;
                    };
                    let face_is_emoji = fonts.face_is_color_emoji(font_idx);
                    let is_primary_font = fonts.primary_font_idx(style) == Some(font_idx);

                    let start = idx;
                    idx += 1;
                    // Color emoji clusters shape individually (each is 1 wide cell
                    // under Mode 2027); non-emoji text extends across contiguous cells
                    // sharing style, script, and font selection. When shaping in a
                    // fallback font (e.g. Apple Symbols after U+00A0 or a symbol
                    // missing from the primary font), re-check `select_font_for_char`
                    // so subsequent ASCII/primary-font characters switch right back
                    // to the primary monospace face instead of staying stuck in the
                    // fallback face. Breaking Arabic runs on whitespace anchors each
                    // cursively joined word directly to its own monospace cell span
                    // so proportional-vs-monospace slack never accumulates into a
                    // large trailing gap at the end of multi-word Arabic phrases.
                    // For LTR Latin/programming runs, also break on cell color
                    // (`style_id`) and block-cursor boundaries so syntax-highlighted
                    // tokens and the character under the cursor never fuse across
                    // different colors.
                    if !emoji && !face_is_emoji && !starts_on_cursor {
                        while idx < run_cells.len() {
                            let next = run_cells[idx];
                            let next_info = cell_info[idx];
                            if next.kind != CellKind::Text
                                || next.style != style
                                || next_info.script != script
                                || next_info.emoji
                                || (break_on_style_or_cursor
                                    && (next.style_id != style_id
                                        || block_cursor_col == Some(next.logical_col)))
                            {
                                break;
                            }
                            let same_font = if is_primary_font {
                                fonts.face_has_glyph(font_idx, next_info.probe)
                            } else {
                                fonts.select_font_for_char(next_info.probe, style, false)
                                    == Some((font_idx, synth_bold))
                            };
                            if !same_font {
                                break;
                            }
                            idx += 1;
                        }
                    }

                    items.push(RunItem::Shaped {
                        cells: start..idx,
                        font_idx,
                        synth_bold: synth_bold && !face_is_emoji,
                        script,
                        is_emoji: emoji || face_is_emoji,
                    });
                }
            }
        }

        // Inside an RTL visual run, items lay out right-to-left logically,
        // i.e. reverse order when emitting visual left-to-right.
        if rtl {
            items.reverse();
        }

        let direction = if rtl { Direction::Rtl } else { Direction::Ltr };
        for item in &items {
            match item.clone() {
                RunItem::Builtin { logical_col, cp } => {
                    if let Some(cached) = builtin::builtin_glyph(cp, metrics, atlas) {
                        let vis_col = bidi.logical_to_visual(logical_col);
                        out_glyphs.push(PlacedGlyph {
                            cached,
                            logical_col,
                            x_px: f32::from(vis_col) * metrics.width_px + cached.left as f32,
                            width_px: cached.width as f32,
                            y_offset: 0.0,
                        });
                    }
                }
                RunItem::Shaped {
                    cells,
                    font_idx,
                    synth_bold,
                    script,
                    is_emoji,
                } => {
                    let item_cells = &run_cells[cells];
                    let item_byte_start = item_cells[0].byte_start;
                    let item_byte_end = item_cells[item_cells.len() - 1].byte_end;
                    let item_text = &para_text[item_byte_start..item_byte_end];

                    // Fast path inside mixed rows: pure printable LTR ASCII runs
                    // without adjacent ligature candidates (e.g. "0123456789", "hello")
                    // go straight through the O(1) ASCII cache without hashing, shaping,
                    // or atlas lookups.
                    let needs_ascii_ligatures = enable_ligatures
                        && !rtl
                        && !is_emoji
                        && item_text.is_ascii()
                        && has_ascii_ligature_pair_bytes(item_text.as_bytes());
                    if !rtl
                        && !is_emoji
                        && !needs_ascii_ligatures
                        && item_text.len() == item_cells.len()
                        && item_text.is_ascii()
                    {
                        for (cell, &b) in item_cells.iter().zip(item_text.as_bytes()) {
                            if b.is_ascii_graphic() {
                                let cached = fonts.rasterize_ascii(b, cell.style, atlas);
                                let vis_col = bidi.logical_to_visual(cell.logical_col);
                                out_glyphs.push(PlacedGlyph {
                                    cached,
                                    logical_col: cell.logical_col,
                                    x_px: f32::from(vis_col) * metrics.width_px
                                        + cached.left as f32,
                                    width_px: cached.width as f32,
                                    y_offset: 0.0,
                                });
                            }
                        }
                        continue;
                    }

                    // Keep OpenType ligatures enabled for complex scripts (Arabic,
                    // Devanagari, etc.) unconditionally; for Latin runs honor the
                    // user's `enable_ligatures` preference.
                    let shape_ligatures = enable_ligatures || script != Script::Latin;
                    self.place_item_cached(
                        item_text,
                        item_byte_start,
                        item_cells,
                        font_idx,
                        synth_bold,
                        shape_ligatures,
                        script,
                        direction,
                        rtl,
                        bidi,
                        metrics,
                        fonts,
                        atlas,
                        out_glyphs,
                    );
                }
            }
        }

        self.scratch_items = items;
        self.scratch_cell_info = cell_info;
    }

    #[allow(clippy::too_many_arguments)]
    fn place_item_cached(
        &mut self,
        item_text: &str,
        item_byte_start: usize,
        item_cells: &[LogicalCell],
        font_idx: u16,
        synth_bold: bool,
        enable_ligatures: bool,
        script: Script,
        direction: Direction,
        rtl: bool,
        bidi: &RowBidiMap,
        metrics: CellMetrics,
        fonts: &mut FontEngine,
        atlas: &mut GlyphAtlas,
        out_glyphs: &mut Vec<PlacedGlyph>,
    ) {
        if item_cells.is_empty() {
            return;
        }

        // Compute the item's visual column span and check whether cell widths are
        // uniform (1 = all narrow, 2 = all wide, 0 = mixed). Uniform-width items
        // cache their already-rasterized relative glyph placements directly.
        let mut vis_min = u16::MAX;
        let mut vis_max = 0u16;
        let first_w = item_cells[0].width;
        let mut uniform_width = first_w;
        for c in item_cells {
            if c.width != first_w {
                uniform_width = 0;
            }
            for w in 0..u16::from(c.width) {
                let vc = bidi.logical_to_visual(c.logical_col + w);
                vis_min = vis_min.min(vc);
                vis_max = vis_max.max(vc + 1);
            }
        }
        if vis_min >= vis_max {
            return;
        }

        let span_left = f32::from(vis_min) * metrics.width_px;
        let script_tag = script.short_name();
        let cell_count = u16::try_from(item_cells.len()).unwrap_or(0);
        let cacheable = uniform_width != 0 && cell_count > 0;

        if cacheable {
            let key_hash = hash_run_key(
                font_idx,
                script_tag,
                direction,
                synth_bold,
                enable_ligatures,
                uniform_width,
                cell_count,
                item_text,
            );
            if let Some(hit) = self.run_cache.get(&key_hash)
                && hit.font_idx == font_idx
                && hit.script_tag == script_tag
                && hit.direction == direction
                && hit.synth_bold == synth_bold
                && hit.enable_ligatures == enable_ligatures
                && hit.cell_width == uniform_width
                && hit.cell_count == cell_count
                && hit.text == item_text
            {
                out_glyphs.reserve(hit.glyphs.len());
                for g in &hit.glyphs {
                    out_glyphs.push(PlacedGlyph {
                        cached: g.cached,
                        logical_col: item_cells[usize::from(g.cell_idx)].logical_col,
                        x_px: span_left + g.x_off_px,
                        width_px: g.width_px,
                        y_offset: g.y_offset,
                    });
                }
                return;
            }

            let mut shaped = std::mem::take(&mut self.scratch_shaped);
            fonts.shape_run_into(
                font_idx,
                item_text,
                Some(script_tag),
                direction,
                enable_ligatures,
                &mut shaped,
            );

            let mut cached_glyphs = Vec::with_capacity(shaped.len());
            place_item_glyphs(
                item_text,
                item_byte_start,
                item_cells,
                &shaped,
                font_idx,
                synth_bold,
                script,
                rtl,
                bidi,
                metrics,
                fonts,
                atlas,
                vis_min,
                vis_max,
                &mut cached_glyphs,
            );
            self.scratch_shaped = shaped;

            out_glyphs.reserve(cached_glyphs.len());
            for g in &cached_glyphs {
                out_glyphs.push(PlacedGlyph {
                    cached: g.cached,
                    logical_col: item_cells[usize::from(g.cell_idx)].logical_col,
                    x_px: span_left + g.x_off_px,
                    width_px: g.width_px,
                    y_offset: g.y_offset,
                });
            }

            if self.run_cache.len() >= MAX_CACHED_RUNS {
                self.run_cache.clear();
            }
            self.run_cache.insert(
                key_hash,
                CachedRun {
                    font_idx,
                    script_tag,
                    direction,
                    synth_bold,
                    enable_ligatures,
                    cell_width: uniform_width,
                    cell_count,
                    text: item_text.to_owned(),
                    glyphs: cached_glyphs,
                },
            );
        } else {
            let mut shaped = std::mem::take(&mut self.scratch_shaped);
            fonts.shape_run_into(
                font_idx,
                item_text,
                Some(script_tag),
                direction,
                enable_ligatures,
                &mut shaped,
            );
            let mut tmp = Vec::with_capacity(shaped.len());
            place_item_glyphs(
                item_text,
                item_byte_start,
                item_cells,
                &shaped,
                font_idx,
                synth_bold,
                script,
                rtl,
                bidi,
                metrics,
                fonts,
                atlas,
                vis_min,
                vis_max,
                &mut tmp,
            );
            self.scratch_shaped = shaped;
            for g in &tmp {
                out_glyphs.push(PlacedGlyph {
                    cached: g.cached,
                    logical_col: item_cells[usize::from(g.cell_idx)].logical_col,
                    x_px: span_left + g.x_off_px,
                    width_px: g.width_px,
                    y_offset: g.y_offset,
                });
            }
        }
    }
}

#[derive(Clone)]
enum RunItem {
    Builtin {
        logical_col: u16,
        cp: u32,
    },
    Shaped {
        cells: Range<usize>,
        font_idx: u16,
        synth_bold: bool,
        script: Script,
        is_emoji: bool,
    },
}

/// Place shaped glyphs of one item relative to its visual span left
/// (`item_vis_min * cw`).
///
/// - Connected cursive Arabic phrases (items containing at least one cursive
///   join) and Devanagari runs (which share a continuous top shirorekha bar)
///   flow at their natural shaped advances inside the item's visual cell span,
///   shrinking only if needed to fit the span—so cursive joins and conjuncts
///   connect cleanly without stretching vertical strokes.
/// - All other runs (Latin, Hebrew, non-joining Arabic, CJK, emoji, Thai)
///   anchor each shaped cluster to its exact visual cell span so every cell
///   lines up on the monospace grid.
#[allow(clippy::too_many_arguments)]
fn place_item_glyphs(
    item_text: &str,
    item_byte_start: usize,
    item_cells: &[LogicalCell],
    shaped: &[ShapedGlyph],
    font_idx: u16,
    synth_bold: bool,
    script: Script,
    rtl: bool,
    bidi: &RowBidiMap,
    metrics: CellMetrics,
    fonts: &mut FontEngine,
    atlas: &mut GlyphAtlas,
    item_vis_min: u16,
    item_vis_max: u16,
    out_glyphs: &mut Vec<CachedPlacedGlyph>,
) {
    if shaped.is_empty() || item_cells.is_empty() {
        return;
    }

    let cw = metrics.width_px;
    let is_arabic_rtl = rtl && script == Script::Arabic;
    let proportional_flow = (is_arabic_rtl
        && item_has_arabic_join(item_text, item_byte_start, item_cells))
        || script == Script::Devanagari;

    if proportional_flow {
        let any_wide = item_cells.iter().any(|c| c.wide);
        let target_w = f32::from(item_vis_max - item_vis_min) * cw;
        let total_adv: f32 = shaped.iter().map(|g| g.x_advance).sum();
        let x_scale = if total_adv > target_w && total_adv > 0.5 {
            target_w / total_adv
        } else {
            1.0
        };
        // Center proportional RTL Arabic words within their own visual cell
        // span so any leftover monospace cell slack distributes symmetrically
        // instead of creating a lopsided gap on the right side.
        let scaled_adv = total_adv * x_scale;
        let origin_x = if is_arabic_rtl && scaled_adv < target_w {
            (target_w - scaled_adv) * 0.5
        } else {
            0.0
        };

        let mut pen_x = 0.0f32;
        for g in shaped {
            if g.glyph_id == 0 {
                pen_x += g.x_advance;
                continue;
            }
            let abs_start = item_byte_start + g.cluster_start;
            let c_idx = item_cells
                .partition_point(|c| c.byte_end <= abs_start)
                .min(item_cells.len() - 1);

            let cached = fonts
                .rasterize_shaped_glyph(font_idx, g.glyph_id, synth_bold, any_wide, false, atlas);
            if cached.width > 0 && cached.height > 0 {
                let (x_off_px, width_px) = if (x_scale - 1.0).abs() < 0.005 {
                    (
                        origin_x + pen_x + g.x_offset + cached.left as f32,
                        cached.width as f32,
                    )
                } else if g.x_advance <= 0.0 {
                    let w = cached.width as f32;
                    let unscaled_center = pen_x + g.x_offset + cached.left as f32 + w * 0.5;
                    (origin_x + unscaled_center * x_scale - w * 0.5, w)
                } else {
                    (
                        origin_x + (pen_x + g.x_offset + cached.left as f32) * x_scale,
                        (cached.width as f32 * x_scale).max(1.0),
                    )
                };
                out_glyphs.push(CachedPlacedGlyph {
                    cached,
                    cell_idx: c_idx as u16,
                    x_off_px,
                    width_px,
                    y_offset: g.y_offset,
                });
            }
            pen_x += g.x_advance;
        }
        return;
    }

    // Per-cluster grid-anchored placement (relative to `item_vis_min * cw`).
    let mut gi = 0usize;
    while gi < shaped.len() {
        let cluster_start = shaped[gi].cluster_start;
        let cluster_end = shaped[gi].cluster_end;
        let mut g_end = gi + 1;
        while g_end < shaped.len()
            && shaped[g_end].cluster_start == cluster_start
            && shaped[g_end].cluster_end == cluster_end
        {
            g_end += 1;
        }
        let cluster_glyphs = &shaped[gi..g_end];
        gi = g_end;

        let abs_start = item_byte_start + cluster_start;
        let abs_end = item_byte_start + cluster_end;
        let c_start = item_cells
            .partition_point(|c| c.byte_end <= abs_start)
            .min(item_cells.len() - 1);
        let c_end = item_cells
            .partition_point(|c| c.byte_start < abs_end)
            .max(c_start + 1)
            .min(item_cells.len());

        let mut vis_min = u16::MAX;
        let mut vis_max = 0u16;
        let mut any_wide = false;
        for c in &item_cells[c_start..c_end] {
            if c.wide {
                any_wide = true;
            }
            for w in 0..u16::from(c.width) {
                let vc = bidi.logical_to_visual(c.logical_col + w);
                vis_min = vis_min.min(vc);
                vis_max = vis_max.max(vc + 1);
            }
        }
        if vis_min >= vis_max {
            continue;
        }

        let rel_left = f32::from(vis_min.saturating_sub(item_vis_min)) * cw;
        let cluster_text = &item_text[cluster_start..cluster_end.min(item_text.len())];
        let constrain_icon = cluster_text
            .chars()
            .next()
            .is_some_and(|ch| is_nerd_font_codepoint(ch) && !builtin::is_builtin(ch as u32));

        let mut pen_x = 0.0f32;
        for g in cluster_glyphs {
            if g.glyph_id == 0 {
                pen_x += g.x_advance;
                continue;
            }
            let cached = fonts.rasterize_shaped_glyph(
                font_idx,
                g.glyph_id,
                synth_bold,
                any_wide,
                constrain_icon,
                atlas,
            );
            if cached.width > 0 && cached.height > 0 {
                out_glyphs.push(CachedPlacedGlyph {
                    cached,
                    cell_idx: c_start as u16,
                    x_off_px: rel_left + pen_x + g.x_offset + cached.left as f32,
                    width_px: cached.width as f32,
                    y_offset: g.y_offset,
                });
            }
            pen_x += g.x_advance;
        }
    }
}

/// Fast check: true when a row contains only ASCII or built-in glyphs, no
/// grapheme clusters, and (when `check_ligatures` is `true`) no adjacent
/// same-style ASCII ligature-candidate pairs, so it can bypass bidi & shaping.
pub(crate) fn row_is_fast_ltr(row: &RenderRow, cols: usize, check_ligatures: bool) -> bool {
    if row.raw.grapheme() {
        return false;
    }
    let n = cols.min(row.raws.len());
    let mut prev_lig = false;
    let mut prev_style_id = 0u16;
    for cell in &row.raws[..n] {
        let tag = cell.content_tag();
        if tag >= 2 {
            prev_lig = false;
            continue;
        }
        if tag != 0 || cell.wide() != CellWide::Narrow {
            return false;
        }
        let cp = cell.cp();
        if cp >= 0x80 && !builtin::is_builtin(cp) {
            return false;
        }
        if check_ligatures {
            let cur_lig = is_ligature_ascii(cp);
            let sid = cell.style_id();
            if prev_lig && cur_lig && sid == prev_style_id {
                return false;
            }
            prev_lig = cur_lig;
            prev_style_id = sid;
        }
    }
    true
}

/// Find the `[start, end)` range of rows belonging to the soft-wrapped
/// paragraph containing `target`.
pub(crate) fn paragraph_bounds(rows: &[RenderRow], target: usize) -> Range<usize> {
    let mut start = target;
    while start > 0 && rows[start - 1].raw.wrap() && rows[start].raw.wrap_continuation() {
        start -= 1;
    }
    let mut end = target + 1;
    while end < rows.len() && rows[end - 1].raw.wrap() && rows[end].raw.wrap_continuation() {
        end += 1;
    }
    start..end
}

/// Compute the [`RowBidiMap`] for a single viewport row, considering its full
/// soft-wrapped paragraph. Returns identity with zero allocations on ASCII rows.
pub(crate) fn row_bidi_map(rows: &[RenderRow], target: usize, cols: usize) -> RowBidiMap {
    if target >= rows.len() || cols == 0 {
        return RowBidiMap::identity();
    }
    let para_range = paragraph_bounds(rows, target);
    if rows[para_range.clone()]
        .iter()
        .all(|r| row_is_fast_ltr(r, cols, false))
    {
        return RowBidiMap::identity();
    }

    let mut para_text = String::with_capacity((para_range.end - para_range.start) * cols);
    let mut target_byte_range = 0..0;
    let mut target_cells: Vec<(u16, u8, usize)> = Vec::with_capacity(cols);

    for (offset, row) in rows[para_range.clone()].iter().enumerate() {
        let is_target = para_range.start + offset == target;
        let row_cols = cols.min(row.raws.len());
        let row_byte_start = para_text.len();
        for x in 0..row_cols {
            let cell = row.raws[x];
            let wide = cell.wide();
            if wide == CellWide::SpacerTail {
                continue;
            }
            let width: u8 = if wide == CellWide::Wide { 2 } else { 1 };
            let b_start = para_text.len();
            let tag = cell.content_tag();
            let cp = cell.cp();
            if wide == CellWide::SpacerHead || tag >= 2 || cp == 0 {
                para_text.push(' ');
            } else {
                para_text.push(char::from_u32(cp).map(sanitize_bidi_char).unwrap_or(' '));
                if tag == 1
                    && let Some(suffix) = row.graphemes.get(x)
                {
                    for &scp in suffix {
                        if let Some(ch) = char::from_u32(scp) {
                            para_text.push(sanitize_bidi_char(ch));
                        }
                    }
                }
            }
            if is_target {
                target_cells.push((x as u16, width, b_start));
            }
        }
        if is_target {
            target_byte_range = row_byte_start..para_text.len();
        }
    }

    if para_text.is_empty() || target_byte_range.is_empty() {
        return RowBidiMap::identity();
    }

    let bidi_info = BidiInfo::new_with_data_source(&FastBidiData, &para_text, Some(Level::ltr()));
    let para_info = &bidi_info.paragraphs[0];
    let (levels, vruns) = bidi_info.visual_runs(para_info, target_byte_range);

    let row_cols = cols.min(rows[target].raws.len());
    let mut l2v: Vec<u16> = (0..row_cols as u16).collect();
    let mut v2l: Vec<u16> = (0..row_cols as u16).collect();
    let mut v_rtl = vec![false; row_cols];
    let mut any_reordered = false;
    let mut any_rtl = false;
    let mut vis_col = 0u16;

    for vrun in vruns {
        let c_start = target_cells.partition_point(|c| c.2 < vrun.start);
        let c_end = target_cells.partition_point(|c| c.2 < vrun.end);
        if c_start >= c_end {
            continue;
        }
        let rtl = levels[vrun.start].is_rtl();
        if rtl {
            any_rtl = true;
            for &(lc_base, width, _) in target_cells[c_start..c_end].iter().rev() {
                for w in 0..u16::from(width) {
                    let lc = lc_base + w;
                    let vc = vis_col + w;
                    if usize::from(lc) < row_cols && usize::from(vc) < row_cols {
                        l2v[usize::from(lc)] = vc;
                        v2l[usize::from(vc)] = lc;
                        v_rtl[usize::from(vc)] = true;
                        if lc != vc {
                            any_reordered = true;
                        }
                    }
                }
                vis_col += u16::from(width);
            }
        } else {
            for &(lc_base, width, _) in &target_cells[c_start..c_end] {
                for w in 0..u16::from(width) {
                    let lc = lc_base + w;
                    let vc = vis_col + w;
                    if usize::from(lc) < row_cols && usize::from(vc) < row_cols {
                        l2v[usize::from(lc)] = vc;
                        v2l[usize::from(vc)] = lc;
                        if lc != vc {
                            any_reordered = true;
                        }
                    }
                }
                vis_col += u16::from(width);
            }
        }
    }

    if any_reordered || any_rtl {
        RowBidiMap {
            logical_to_visual: l2v,
            visual_to_logical: v2l,
            visual_is_rtl: v_rtl,
        }
    } else {
        RowBidiMap::identity()
    }
}

/// Replace Unicode paragraph separators so `unicode-bidi` always treats our
/// soft-wrapped terminal paragraph as a single paragraph.
#[inline]
fn sanitize_bidi_char(ch: char) -> char {
    match ch {
        '\n' | '\r' | '\u{000B}' | '\u{001C}'..='\u{001F}' | '\u{0085}' | '\u{2029}' => ' ',
        other => other,
    }
}

/// Fast Unicode script lookup with O(1) inline ranges for ASCII, Arabic,
/// Hebrew, CJK/Kana, Devanagari, and Thai, falling back to `unicode_script`.
/// Exhaustively verified against `UnicodeScript::script` for all 1,112,064
/// Unicode scalar values in unit tests.
#[inline]
fn fast_script(ch: char) -> Script {
    let cp = ch as u32;
    if cp < 0x80 {
        return if (b'A' as u32..=b'Z' as u32).contains(&cp)
            || (b'a' as u32..=b'z' as u32).contains(&cp)
        {
            Script::Latin
        } else {
            Script::Common
        };
    }
    match cp {
        0x0620..=0x063F | 0x0641..=0x064A | 0x0660..=0x0669 | 0x066E..=0x066F => Script::Arabic,
        0x064B..=0x0655 => Script::Inherited,
        0x0591..=0x05BD | 0x05D0..=0x05EA => Script::Hebrew,
        0x4E00..=0x9FFF => Script::Han,
        0x3041..=0x3096 => Script::Hiragana,
        0x30A1..=0x30FA => Script::Katakana,
        0x0900..=0x0950 | 0x0955..=0x0963 | 0x0966..=0x097F => Script::Devanagari,
        0x0E01..=0x0E3A | 0x0E40..=0x0E5B => Script::Thai,
        _ => ch.script(),
    }
}

/// Single-pass cell analysis returning `(strong_script, probe_char, is_emoji_presentation)`.
#[inline]
fn analyze_cell(s: &str) -> (Option<Script>, char, bool) {
    let bytes = s.as_bytes();
    // Instant fast path for single-byte ASCII cells (digits, Latin, punctuation).
    if bytes.len() == 1 && bytes[0] < 0x80 {
        let ch = bytes[0] as char;
        let strong = if bytes[0].is_ascii_alphabetic() {
            Some(Script::Latin)
        } else {
            None
        };
        return (strong, ch, false);
    }

    let mut strong: Option<Script> = None;
    let mut probe: Option<char> = None;
    let mut first_char: Option<char> = None;
    let mut has_vs15 = false;
    let mut has_vs16_or_mod = false;
    let mut has_zwj = false;
    let mut has_pictographic = false;
    let mut has_default_emoji = false;

    for ch in s.chars() {
        if first_char.is_none() {
            first_char = Some(ch);
        }
        let cp = ch as u32;
        if cp >= 0x200D {
            match cp {
                0xFE0E => has_vs15 = true,
                0xFE0F | 0x20E3 | 0x1F3FB..=0x1F3FF => has_vs16_or_mod = true,
                0x200D => has_zwj = true,
                0x1F1E6..=0x1F1FF => {
                    has_pictographic = true;
                    has_default_emoji = true;
                }
                0x2300..=0x23FF | 0x2600..=0x27BF | 0x2B00..=0x2BFF | 0x1F300..=0x1FAFF => {
                    has_pictographic = true;
                    if nd7term::width::codepoint_width(cp) == 2 {
                        has_default_emoji = true;
                    }
                }
                _ => {}
            }
        }
        if strong.is_none() || probe.is_none() {
            let sc = fast_script(ch);
            if strong.is_none()
                && !matches!(sc, Script::Common | Script::Inherited | Script::Unknown)
            {
                strong = Some(sc);
            }
            if probe.is_none()
                && !ch.is_whitespace()
                && !matches!(sc, Script::Inherited | Script::Unknown)
            {
                probe = Some(ch);
            }
        }
    }

    let emoji =
        !has_vs15 && (has_vs16_or_mod || has_default_emoji || (has_zwj && has_pictographic));
    (strong, probe.or(first_char).unwrap_or(' '), emoji)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ArabicJoin {
    /// Non-joining (digits, punctuation, Hamza, ZWNJ, etc.).
    None,
    /// Transparent combining marks (harakat/tashkeel).
    Transparent,
    /// Right-joining only (joins to preceding logical letter = visual right):
    /// alef, dal, thal, reh, zain, waw, teh marbuta, etc.
    Right,
    /// Dual-joining (joins on both sides): beh, teh, jeem, seen, lam, meem, etc.
    Dual,
    /// Join-causing (tatweel U+0640, ZWJ U+200D): behaves as dual-joining.
    Causing,
}

impl ArabicJoin {
    #[inline]
    fn can_join_right(self) -> bool {
        matches!(self, Self::Right | Self::Dual | Self::Causing)
    }

    #[inline]
    fn can_join_left(self) -> bool {
        matches!(self, Self::Dual | Self::Causing)
    }
}

/// Unicode Arabic joining type for Arabic, Persian, and Urdu codepoints.
fn arabic_joining_type(ch: char) -> ArabicJoin {
    let cp = ch as u32;
    match cp {
        0x200D | 0x0640 => ArabicJoin::Causing,
        0x200C | 0x0621 | 0x0660..=0x0669 | 0x06F0..=0x06F9 => ArabicJoin::None,
        // Harakat, tashkeel, Koranic annotation marks (transparent).
        0x0610..=0x061A
        | 0x064B..=0x065F
        | 0x0670
        | 0x06D6..=0x06DC
        | 0x06DF..=0x06E4
        | 0x06E7..=0x06E8
        | 0x06EA..=0x06ED => ArabicJoin::Transparent,
        // Right-joining letters (Arabic, Persian, Urdu).
        0x0622..=0x0625
        | 0x0627
        | 0x0629
        | 0x062F..=0x0632
        | 0x0648
        | 0x0671..=0x0673
        | 0x0675..=0x0677
        | 0x0688..=0x0699
        | 0x06C0
        | 0x06C3..=0x06CB
        | 0x06CD
        | 0x06CF
        | 0x06D2..=0x06D3
        | 0x06D5
        | 0x06EE..=0x06EF => ArabicJoin::Right,
        // Remaining Arabic letters in U+0620..=U+06D3 and Arabic Supplement/Extended-A.
        0x0620
        | 0x0626
        | 0x0628
        | 0x062A..=0x062E
        | 0x0633..=0x063F
        | 0x0641..=0x0647
        | 0x0649..=0x064A
        | 0x066E..=0x066F
        | 0x0678..=0x0687
        | 0x069A..=0x06BF
        | 0x06C1..=0x06C2
        | 0x06CC
        | 0x06CE
        | 0x06D0..=0x06D1
        | 0x06FA..=0x06FC
        | 0x06FF
        | 0x0750..=0x077F
        | 0x08A0..=0x08C9 => ArabicJoin::Dual,
        _ => ArabicJoin::None,
    }
}

/// Effective joining types at the start and end of a text slice, skipping
/// transparent combining marks.
fn slice_edge_joins(s: &str) -> (ArabicJoin, ArabicJoin) {
    let first = s
        .chars()
        .map(arabic_joining_type)
        .find(|&j| j != ArabicJoin::Transparent)
        .unwrap_or(ArabicJoin::None);
    let last = s
        .chars()
        .rev()
        .map(arabic_joining_type)
        .find(|&j| j != ArabicJoin::Transparent)
        .unwrap_or(ArabicJoin::None);
    (first, last)
}

/// Whether any adjacent pair of cells in `item_cells` forms a cursive Arabic join.
fn item_has_arabic_join(
    item_text: &str,
    item_byte_start: usize,
    item_cells: &[LogicalCell],
) -> bool {
    let mut prev_can_left = false;
    for cell in item_cells {
        let rel_start = cell.byte_start - item_byte_start;
        let rel_end = cell.byte_end - item_byte_start;
        let (first, last) = slice_edge_joins(&item_text[rel_start..rel_end]);
        if prev_can_left && first.can_join_right() {
            return true;
        }
        prev_can_left = last.can_join_left();
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fast_bidi_data_matches_hardcoded_for_all_unicode() {
        for ch in '\0'..=char::MAX {
            let expected = HardcodedBidiData.bidi_class(ch);
            let actual = FastBidiData.bidi_class(ch);
            assert_eq!(
                actual, expected,
                "FastBidiData mismatch at U+{:04X}",
                ch as u32
            );
            let needs_bidi = matches!(
                expected,
                BidiClass::R
                    | BidiClass::AL
                    | BidiClass::AN
                    | BidiClass::RLE
                    | BidiClass::RLO
                    | BidiClass::RLI
                    | BidiClass::LRE
                    | BidiClass::LRO
                    | BidiClass::LRI
                    | BidiClass::FSI
                    | BidiClass::PDF
                    | BidiClass::PDI
            );
            if needs_bidi {
                assert!(
                    is_rtl_or_bidi_ctrl(ch),
                    "is_rtl_or_bidi_ctrl missed U+{:04X} (class {:?})",
                    ch as u32,
                    expected
                );
            }
        }
    }

    #[test]
    fn fast_script_matches_unicode_script_for_all_unicode() {
        for ch in '\0'..=char::MAX {
            assert_eq!(
                fast_script(ch),
                ch.script(),
                "fast_script mismatch at U+{:04X}",
                ch as u32
            );
        }
    }

    #[test]
    fn ascii_after_fallback_symbol_or_nbsp_stays_in_primary_font() {
        use nd7term::grid::{Config, Terminal};
        use nd7term::render::RenderState;

        let mut term = Terminal::new(Config::new(40, 4));
        // Reproduces Claude Code's prompt: U+276F + U+00A0 (NBSP) + "why why".
        // Also tests a fallback symbol directly followed by ASCII ("⏻why why").
        term.feed(b"\xE2\x9D\xAF\xC2\xA0why why\r\n\xE2\x8F\xBBwhy why");

        let mut rs = RenderState::new();
        rs.update(&mut term);

        let mut fonts = FontEngine::new(20.0, 2.0, Some("JetBrainsMono Nerd Font Mono"));
        let mut atlas = GlyphAtlas::new();
        let mut layout = LayoutEngine::new();
        let rows = rs.row_data();

        for row_idx in 0..2 {
            let mut out = vec![RowLayout::default()];
            layout.layout_paragraph(
                rows,
                row_idx..row_idx + 1,
                40,
                true,
                None,
                &mut fonts,
                &mut atlas,
                &mut out,
            );
            let glyphs = &out[0].glyphs;
            // In row 0: col 0='❯', col 1=NBSP, cols 2..5="why", col 5=' ', cols 6..9="why".
            // In row 1: col 0='⏻', cols 1..4="why", col 4=' ', cols 5..8="why".
            let (first_start, second_start) = if row_idx == 0 {
                (2u16, 6u16)
            } else {
                (1u16, 5u16)
            };
            for offset in 0..3u16 {
                let g1 = glyphs
                    .iter()
                    .find(|g| g.logical_col == first_start + offset)
                    .expect("first word glyph");
                let g2 = glyphs
                    .iter()
                    .find(|g| g.logical_col == second_start + offset)
                    .expect("second word glyph");
                assert_eq!(
                    g1.cached, g2.cached,
                    "row {row_idx} char {offset} after fallback symbol must use the exact same primary font glyph as the second word"
                );
            }
        }
    }

    #[test]
    fn blank_unicode_spaces_emit_no_glyphs_and_skip_fallback() {
        use nd7term::grid::{Config, Terminal};
        use nd7term::render::RenderState;

        assert!(is_blank_space(0x0020));
        assert!(is_blank_space(0x00A0));
        assert!(is_blank_space(0x2003));
        assert!(is_blank_space(0x3000));
        assert!(!is_blank_space('A' as u32));

        let mut term = Terminal::new(Config::new(20, 2));
        // NBSP (U+00A0) and em-space (U+2003) between ASCII words.
        term.feed("a\u{00A0}b\u{2003}c".as_bytes());

        let mut rs = RenderState::new();
        rs.update(&mut term);

        let mut fonts = FontEngine::new(14.0, 2.0, None);
        let loaded_before = fonts.loaded_font_count();
        let mut atlas = GlyphAtlas::new();
        let mut layout = LayoutEngine::new();
        let mut out = vec![RowLayout::default()];
        layout.layout_paragraph(
            rs.row_data(),
            0..1,
            20,
            false,
            None,
            &mut fonts,
            &mut atlas,
            &mut out,
        );

        // Only 'a', 'b', 'c' emit glyphs; blank Unicode spaces emit nothing and
        // never trigger fallback font loading.
        assert_eq!(out[0].glyphs.len(), 3);
        assert_eq!(
            out[0]
                .glyphs
                .iter()
                .map(|g| g.logical_col)
                .collect::<Vec<_>>(),
            vec![0, 2, 4]
        );
        assert_eq!(fonts.loaded_font_count(), loaded_before);
    }

    #[test]
    fn programming_ligature_candidates_and_shaping_respect_toggle_style_and_cursor() {
        use nd7term::grid::{Config, Terminal};
        use nd7term::render::RenderState;

        // Candidate pair detection: plain prose stays on the O(1) fast path.
        assert!(!has_ascii_ligature_pair_bytes(b"hello world 123"));
        assert!(!has_ascii_ligature_pair_bytes(b"foo.bar, baz-qux!"));
        assert!(has_ascii_ligature_pair_bytes(b"a -> b"));
        assert!(has_ascii_ligature_pair_bytes(b"x != y"));
        assert!(has_ascii_ligature_pair_bytes(b"a === b"));
        assert!(has_ascii_ligature_pair_bytes(b"std::io"));

        // Verify real OpenType ligature substitution when a ligature font is installed.
        let mut fonts = FontEngine::new(14.0, 2.0, Some("JetBrainsMono Nerd Font Mono"));
        if !fonts.has_programming_ligatures() {
            return;
        }

        let mut term = Terminal::new(Config::new(24, 2));
        // Row 0: plain `-> != ===` (same style); Row 1: syntax-colored `-` + `>` (different styles).
        term.feed(b"-> != ===\r\n\x1b[31m-\x1b[32m>\x1b[0m");

        let mut rs = RenderState::new();
        rs.update(&mut term);
        let rows = rs.row_data();

        // Row 0 drops off fast path when ligatures enabled, stays fast when disabled.
        assert!(!row_is_fast_ltr(&rows[0], 24, true));
        assert!(row_is_fast_ltr(&rows[0], 24, false));
        // Row 1 has differently styled `-` and `>`, so it never leaves fast path.
        assert!(row_is_fast_ltr(&rows[1], 24, true));

        let mut atlas = GlyphAtlas::new();
        let mut layout = LayoutEngine::new();

        let mut with_lig = vec![RowLayout::default()];
        layout.layout_paragraph(
            rows,
            0..1,
            24,
            true,
            None,
            &mut fonts,
            &mut atlas,
            &mut with_lig,
        );

        let mut without_lig = vec![RowLayout::default()];
        layout.layout_paragraph(
            rows,
            0..1,
            24,
            false,
            None,
            &mut fonts,
            &mut atlas,
            &mut without_lig,
        );

        assert_ne!(
            with_lig[0]
                .glyphs
                .iter()
                .map(|g| g.cached)
                .collect::<Vec<_>>(),
            without_lig[0]
                .glyphs
                .iter()
                .map(|g| g.cached)
                .collect::<Vec<_>>(),
            "JetBrains Mono should produce ligated glyphs when enable_ligatures=true"
        );

        // Block cursor on col 0 (`-` of `->`) breaks the `->` ligature into unligated glyphs.
        let mut with_cursor = vec![RowLayout::default()];
        layout.layout_paragraph(
            rows,
            0..1,
            24,
            true,
            Some((0, 0)),
            &mut fonts,
            &mut atlas,
            &mut with_cursor,
        );
        let arrow_with_cursor: Vec<_> = with_cursor[0]
            .glyphs
            .iter()
            .filter(|g| g.logical_col <= 1)
            .map(|g| g.cached)
            .collect();
        let arrow_unligated: Vec<_> = without_lig[0]
            .glyphs
            .iter()
            .filter(|g| g.logical_col <= 1)
            .map(|g| g.cached)
            .collect();
        assert_eq!(
            arrow_with_cursor, arrow_unligated,
            "block cursor on a ligature must reveal unligated characters"
        );
    }
}
