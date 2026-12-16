//! Narrow internal text-shaping boundary isolating `harfrust`.
//!
//! No `harfrust` type crosses this module's API: callers pass a [`ShaperFace`],
//! UTF-8 text, an ISO 15924 script tag (optional), a [`Direction`], and a pixel
//! size, and receive visual-order [`ShapedGlyph`]s with contiguous source byte
//! cluster ranges. Swapping the underlying shaper touches only this file.

use std::sync::Arc;

/// Shaping direction, taken from the UAX #9 bidi run level rather than the
/// script (digits inside an Arabic sentence are an LTR run of Arabic-script
/// characters).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub(crate) enum Direction {
    Ltr,
    Rtl,
}

/// One positioned glyph emitted by shaping a run, in visual left-to-right order.
#[derive(Debug, Clone, Copy, PartialEq)]
pub(crate) struct ShapedGlyph {
    pub glyph_id: u16,
    /// Start byte offset (inclusive) of this glyph's cluster in the shaped slice.
    pub cluster_start: usize,
    /// End byte offset (exclusive) of this glyph's cluster in the shaped slice.
    pub cluster_end: usize,
    /// Horizontal advance in physical pixels.
    pub x_advance: f32,
    /// Horizontal offset from the current pen position in physical pixels.
    pub x_offset: f32,
    /// Vertical offset from the baseline in physical pixels (positive = up).
    pub y_offset: f32,
}

/// Prepared font face owned by `FontEngine` for shaping.
///
/// Wraps the shaper's parsed face over the shared mmap/byte buffer so layout
/// tables and shape plans stay cached for the lifetime of the loaded font.
pub(crate) struct ShaperFace {
    font: harfrust::Font,
    upem: u16,
}

impl ShaperFace {
    /// Build a shaper face over shared font bytes and TTC face `index`.
    pub(crate) fn new(bytes: Arc<dyn AsRef<[u8]> + Send + Sync>, index: u32) -> Option<Self> {
        let font = harfrust::Font::new(bytes, index)?;
        let upem = font.units_per_em().max(1);
        Some(Self { font, upem })
    }
}

/// Explicit OpenType feature overrides used to suppress coding/contextual
/// ligatures (`calt`, `liga`, `dlig`) on Latin runs when ligatures are disabled.
const DISABLE_LIGATURE_FEATURES: [harfrust::Feature; 3] = [
    harfrust::Feature {
        tag: harfrust::Tag::new(b"calt"),
        value: 0,
        start: harfrust::Feature::GLOBAL_START,
        end: harfrust::Feature::GLOBAL_END,
    },
    harfrust::Feature {
        tag: harfrust::Tag::new(b"liga"),
        value: 0,
        start: harfrust::Feature::GLOBAL_START,
        end: harfrust::Feature::GLOBAL_END,
    },
    harfrust::Feature {
        tag: harfrust::Tag::new(b"dlig"),
        value: 0,
        start: harfrust::Feature::GLOBAL_START,
        end: harfrust::Feature::GLOBAL_END,
    },
];

/// Internal shaper interface implemented by the active shaping backend.
pub(crate) trait TextShaper {
    /// Shape `text` with `face` at `font_size_px`, writing visual left-to-right
    /// glyphs into `out`.
    ///
    /// `script_tag` is an optional 4-byte ISO 15924 script tag (e.g. `"Arab"`,
    /// `"Hebr"`, `"Deva"`, `"Thai"`, `"Latn"`). When `enable_ligatures` is
    /// `false`, `calt`/`liga`/`dlig` are explicitly disabled.
    #[allow(clippy::too_many_arguments)]
    fn shape(
        &mut self,
        face: &ShaperFace,
        text: &str,
        script_tag: Option<&str>,
        direction: Direction,
        font_size_px: f32,
        enable_ligatures: bool,
        out: &mut Vec<ShapedGlyph>,
    );
}

/// Active shaper backend backed by `harfrust`.
pub(crate) struct Shaper {
    buffer: harfrust::Buffer,
    cluster_bounds: Vec<u32>,
}

impl Default for Shaper {
    fn default() -> Self {
        Self::new()
    }
}

impl Shaper {
    pub(crate) fn new() -> Self {
        Self {
            buffer: harfrust::Buffer::new(),
            cluster_bounds: Vec::with_capacity(128),
        }
    }
}

impl TextShaper for Shaper {
    fn shape(
        &mut self,
        face: &ShaperFace,
        text: &str,
        script_tag: Option<&str>,
        direction: Direction,
        font_size_px: f32,
        enable_ligatures: bool,
        out: &mut Vec<ShapedGlyph>,
    ) {
        out.clear();
        if text.is_empty() {
            return;
        }

        self.buffer.clear();
        self.buffer.push_str(text);
        self.buffer.set_direction(match direction {
            Direction::Ltr => harfrust::Direction::LeftToRight,
            Direction::Rtl => harfrust::Direction::RightToLeft,
        });
        if let Some(script) = script_tag.and_then(|tag| tag.parse::<harfrust::Script>().ok()) {
            self.buffer.set_script(Some(script));
        } else {
            self.buffer.guess_segment_properties();
        }

        let shaper_font = harfrust::ShaperFont::new(&face.font);
        let options = if enable_ligatures {
            harfrust::ShapeOptions::new()
        } else {
            harfrust::ShapeOptions::new().features(&DISABLE_LIGATURE_FEATURES)
        };
        let _ = harfrust::shape(&shaper_font, &mut self.buffer, options);

        let scale = font_size_px / f32::from(face.upem);
        let infos = self.buffer.glyph_infos();
        let positions = self.buffer.glyph_positions();

        // Each glyph's `cluster` is the smallest source byte offset in its
        // cluster. Recover cluster ends from the next distinct cluster start.
        self.cluster_bounds.clear();
        self.cluster_bounds.extend(infos.iter().map(|i| i.cluster));
        self.cluster_bounds.sort_unstable();
        self.cluster_bounds.dedup();

        out.reserve(infos.len());
        for (info, pos) in infos.iter().zip(positions.iter()) {
            let Ok(glyph_id) = u16::try_from(info.glyph_id) else {
                continue;
            };
            let cluster_start = (info.cluster as usize).min(text.len());
            let cluster_end = match self.cluster_bounds.binary_search(&info.cluster) {
                Ok(k) if k + 1 < self.cluster_bounds.len() => {
                    (self.cluster_bounds[k + 1] as usize).min(text.len())
                }
                _ => text.len(),
            };
            out.push(ShapedGlyph {
                glyph_id,
                cluster_start,
                cluster_end: cluster_end.max(cluster_start),
                x_advance: pos.x_advance as f32 * scale,
                x_offset: pos.x_offset as f32 * scale,
                y_offset: pos.y_offset as f32 * scale,
            });
        }
    }
}
