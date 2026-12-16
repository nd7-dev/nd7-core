//! Portable Rust font discovery, shaping, and rasterization (`fontdb` + `shaper` + `swash`).
//!
//! Works identically on macOS and Linux without CoreText or FreeType:
//! - Fast-loads primary monospace + emoji/symbol/complex-script fonts on demand,
//!   lazily scanning the full `fontdb::Database` only if a custom family or
//!   uncovered fallback glyph is encountered.
//! - Shapes runs via the internal [`crate::shaper`] boundary and rasterizes
//!   monochrome outlines (`AtlasKind::Mask`) and color emoji bitmaps/COLR
//!   (`AtlasKind::Color`) with `swash::scale` into [`GlyphAtlas`].

use std::collections::HashMap;
use std::fs::File;
use std::path::Path;
use std::sync::Arc;

use fontdb::{Database, Family, ID, Query, Style as DbStyle, Weight};
use memmap2::Mmap;
use swash::scale::{Render, ScaleContext, Source, StrikeWith, image::Content};
use swash::{CacheKey, FontRef};

use crate::atlas::{AtlasKind, CachedGlyph, GlyphAtlas, GlyphBitmap, GlyphKey};
use crate::shaper::{Direction, ShapedGlyph, Shaper, ShaperFace, TextShaper};

/// Font style slot for a terminal cell.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[repr(u8)]
pub enum FontStyle {
    Regular = 0,
    Bold = 1,
    Italic = 2,
    BoldItalic = 3,
}

impl FontStyle {
    #[inline]
    pub const fn from_flags(bold: bool, italic: bool) -> Self {
        match (bold, italic) {
            (false, false) => Self::Regular,
            (true, false) => Self::Bold,
            (false, true) => Self::Italic,
            (true, true) => Self::BoldItalic,
        }
    }

    #[inline]
    pub const fn index(self) -> usize {
        self as usize
    }

    #[inline]
    pub const fn is_bold(self) -> bool {
        matches!(self, Self::Bold | Self::BoldItalic)
    }

    #[inline]
    pub const fn is_italic(self) -> bool {
        matches!(self, Self::Italic | Self::BoldItalic)
    }
}

/// Physical-pixel metrics for the monospace terminal cell grid.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct CellMetrics {
    pub font_size_pt: f32,
    pub scale_factor: f32,
    pub font_size_px: f32,
    pub width_px: f32,
    pub height_px: f32,
    pub baseline_px: f32,
    pub underline_pos_px: f32,
    pub underline_thickness_px: f32,
    pub strikeout_pos_px: f32,
    pub strikeout_thickness_px: f32,
}

impl CellMetrics {
    /// Fallback metrics used only when no fonts exist on the system (e.g. minimal CI container).
    pub fn fallback(font_size_pt: f32, scale_factor: f32) -> Self {
        let font_size_px = (font_size_pt * scale_factor).max(8.0);
        let width_px = (font_size_px * 0.6).round().max(4.0);
        let height_px = (font_size_px * 1.25).round().max(8.0);
        let baseline_px = (height_px * 0.8).round();
        let thickness = (scale_factor.max(1.0)).round();
        Self {
            font_size_pt,
            scale_factor,
            font_size_px,
            width_px,
            height_px,
            baseline_px,
            underline_pos_px: (baseline_px + thickness * 2.0).min(height_px - thickness),
            underline_thickness_px: thickness,
            strikeout_pos_px: (baseline_px * 0.65).round(),
            strikeout_thickness_px: thickness,
        }
    }
}

/// A single positioned glyph emitted by shaping a terminal cell or grapheme cluster.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct PositionedGlyph {
    pub cached: CachedGlyph,
    pub x_offset: f32,
    pub y_offset: f32,
}

enum FontBytes {
    Mapped(Mmap),
    Owned(Vec<u8>),
}

impl FontBytes {
    #[inline]
    fn as_slice(&self) -> &[u8] {
        match self {
            Self::Mapped(m) => m,
            Self::Owned(v) => v,
        }
    }
}

impl AsRef<[u8]> for FontBytes {
    #[inline]
    fn as_ref(&self) -> &[u8] {
        self.as_slice()
    }
}

struct LoadedFont {
    data: Arc<FontBytes>,
    offset: u32,
    face_index: u32,
    key: CacheKey,
    is_color_emoji: bool,
    shaper_face: Option<ShaperFace>,
    shaper_attempted: bool,
}

impl LoadedFont {
    fn from_bytes(data: Arc<FontBytes>, index: u32, is_color_emoji: bool) -> Option<Self> {
        let font = FontRef::from_index(data.as_slice(), index as usize)?;
        let offset = font.offset;
        let key = font.key;
        Some(Self {
            data,
            offset,
            face_index: index,
            key,
            is_color_emoji,
            shaper_face: None,
            shaper_attempted: false,
        })
    }

    /// Lazily construct the internal [`ShaperFace`] on first shaping request for this font.
    #[inline]
    fn shaper_face(&mut self) -> Option<&ShaperFace> {
        if !self.shaper_attempted {
            self.shaper_attempted = true;
            let blob: Arc<dyn AsRef<[u8]> + Send + Sync> = self.data.clone();
            self.shaper_face = ShaperFace::new(blob, self.face_index);
        }
        self.shaper_face.as_ref()
    }

    #[inline]
    fn as_ref(&self) -> FontRef<'_> {
        FontRef {
            data: self.data.as_slice(),
            offset: self.offset,
            key: self.key,
        }
    }

    #[inline]
    fn has_glyph(&self, ch: char) -> bool {
        self.as_ref().charmap().map(ch) != 0
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct ClusterCacheKey {
    style: FontStyle,
    wide: bool,
    text: String,
}

/// Direct-mapped entry for `fallback_fast`: `(packed_key, cached_font_choice)`.
type FallbackFastSlot = (u64, Option<(u16, bool)>);

/// Lazy loading state for one entry in `FAST_FALLBACK_PATHS`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum FallbackSlot {
    Unloaded,
    Loaded(u16),
    Missing,
}

/// Portable font discovery, shaping, and rasterization engine.
pub struct FontEngine {
    db: Database,
    fallback_slots: Vec<FallbackSlot>,
    nerd_fallbacks_loaded: bool,
    system_fonts_loaded: bool,
    db_fallback_ids: Option<Vec<ID>>,
    fonts: Vec<LoadedFont>,
    /// Font index for each of `[Regular, Bold, Italic, BoldItalic]`, plus whether
    /// bold must be synthesized by the rasterizer.
    primary: [(Option<u16>, bool); 4],
    /// Whether the active primary monospace face actually performs OpenType
    /// programming-operator ligature substitutions (`->`, `!=`, `==`, `<=`, etc.).
    /// Cached once per primary font load so non-ligature fonts (SF Mono, Menlo)
    /// stay 100% on the zero-shaping ASCII fast path.
    has_programming_ligatures: bool,
    /// Fallback font indices actually matched and activated during font selection.
    fallbacks: Vec<u16>,
    /// Maps `(fontdb::ID)` -> index in `self.fonts` to avoid duplicate loads.
    id_to_font: HashMap<ID, u16>,
    /// Requested family name (None = auto monospace).
    requested_family: Option<String>,
    metrics: CellMetrics,
    shaper: Shaper,
    scale_ctx: ScaleContext,
    /// Identifier embedded in `GlyphKey::engine_id` to prevent cross-engine atlas collisions.
    engine_id: u16,
    /// Last observed `GlyphAtlas::clear_count()` so shared atlas evictions invalidate caches.
    atlas_clear_count: u64,
    /// Monotonically incremented whenever font size, scale, or caches are invalidated.
    cache_generation: u64,
    /// Fast O(1) cache for printable ASCII `0x20..=0x7E` per style.
    ascii_cache: [[Option<CachedGlyph>; 96]; 4],
    /// Cache for single-cluster shaping calls (`shape_cluster`).
    cluster_cache: HashMap<ClusterCacheKey, Vec<PositionedGlyph>>,
    /// Per-character font selection cache keyed by `(char, style, prefer_emoji)`.
    fallback_cache: HashMap<(char, FontStyle, bool), Option<(u16, bool)>>,
    /// Direct-mapped fast cache in front of `fallback_cache` (avoids SipHash on hits).
    fallback_fast: Box<[FallbackFastSlot; 1024]>,
    /// Direct-mapped `(font_idx, char) -> bool` glyph coverage cache (avoids repeated cmap lookups).
    coverage_cache: Box<[(u64, bool); 2048]>,
    /// Scratch buffer used by `shape_cluster_uncached`.
    scratch_shaped: Vec<ShapedGlyph>,
}

/// Curated fast-path system font files so startup does not scan 500+ fonts.
#[cfg(target_os = "macos")]
const FAST_MONO_PATHS: &[&str] = &[
    "/System/Library/Fonts/SFNSMono.ttf",
    "/System/Library/Fonts/SFNSMonoItalic.ttf",
    "/System/Library/Fonts/Menlo.ttc",
    "/System/Library/Fonts/Monaco.ttf",
];

/// Ordered fallback faces on macOS: emoji, symbols, native complex-script faces
/// (Arabic, Hebrew, Devanagari, Thai), CJK, then broad catch-all last so
/// `Arial Unicode` never shadows script faces with modern layout tables.
#[cfg(target_os = "macos")]
const FAST_FALLBACK_PATHS: &[(&str, bool)] = &[
    ("/System/Library/Fonts/Apple Color Emoji.ttc", true),
    ("/System/Library/Fonts/Apple Symbols.ttf", false),
    ("/System/Library/Fonts/SFArabic.ttf", false),
    ("/System/Library/Fonts/GeezaPro.ttc", false),
    ("/System/Library/Fonts/SFHebrew.ttf", false),
    ("/System/Library/Fonts/Kohinoor.ttc", false),
    ("/System/Library/Fonts/Supplemental/Thonburi.ttc", false),
    ("/System/Library/Fonts/Supplemental/Ayuthaya.ttf", false),
    ("/System/Library/Fonts/PingFang.ttc", false),
    ("/System/Library/Fonts/Hiragino Sans GB.ttc", false),
    (
        "/System/Library/Fonts/Supplemental/Arial Unicode.ttf",
        false,
    ),
];

#[cfg(not(target_os = "macos"))]
const FAST_MONO_PATHS: &[&str] = &[
    "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf",
    "/usr/share/fonts/truetype/dejavu/DejaVuSansMono-Bold.ttf",
    "/usr/share/fonts/truetype/dejavu/DejaVuSansMono-Oblique.ttf",
    "/usr/share/fonts/truetype/dejavu/DejaVuSansMono-BoldOblique.ttf",
    "/usr/share/fonts/truetype/liberation/LiberationMono-Regular.ttf",
    "/usr/share/fonts/truetype/liberation/LiberationMono-Bold.ttf",
    "/usr/share/fonts/TTF/DejaVuSansMono.ttf",
];

#[cfg(not(target_os = "macos"))]
const FAST_FALLBACK_PATHS: &[(&str, bool)] = &[
    ("/usr/share/fonts/truetype/noto/NotoColorEmoji.ttf", true),
    (
        "/usr/share/fonts/truetype/noto/NotoSansArabic-Regular.ttf",
        false,
    ),
    (
        "/usr/share/fonts/truetype/noto/NotoSansHebrew-Regular.ttf",
        false,
    ),
    (
        "/usr/share/fonts/truetype/noto/NotoSansDevanagari-Regular.ttf",
        false,
    ),
    (
        "/usr/share/fonts/truetype/noto/NotoSansThai-Regular.ttf",
        false,
    ),
    ("/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf", false),
];

const PREFERRED_MONO_FAMILIES: &[&str] = &[
    "SF Mono",
    "Menlo",
    "JetBrains Mono",
    "Fira Code",
    "Hack",
    "Monaco",
    "DejaVu Sans Mono",
    "Liberation Mono",
    "Courier New",
];

impl FontEngine {
    /// Initialize a font engine for `font_size_pt` at `scale_factor` and optional `family`.
    pub fn new(font_size_pt: f32, scale_factor: f32, family: Option<&str>) -> Self {
        Self::new_with_id(font_size_pt, scale_factor, family, 0)
    }

    /// Initialize a font engine tagged with `engine_id` for safe sharing of a [`GlyphAtlas`].
    pub(crate) fn new_with_id(
        font_size_pt: f32,
        scale_factor: f32,
        family: Option<&str>,
        engine_id: u16,
    ) -> Self {
        let mut engine = Self {
            db: Database::new(),
            fallback_slots: vec![FallbackSlot::Unloaded; FAST_FALLBACK_PATHS.len()],
            nerd_fallbacks_loaded: false,
            system_fonts_loaded: false,
            db_fallback_ids: None,
            fonts: Vec::new(),
            primary: [(None, false); 4],
            has_programming_ligatures: false,
            fallbacks: Vec::new(),
            id_to_font: HashMap::new(),
            requested_family: family.filter(|s| !s.is_empty()).map(str::to_owned),
            metrics: CellMetrics::fallback(font_size_pt, scale_factor),
            shaper: Shaper::new(),
            scale_ctx: ScaleContext::new(),
            engine_id,
            atlas_clear_count: 0,
            cache_generation: 1,
            ascii_cache: [[None; 96]; 4],
            cluster_cache: HashMap::with_capacity(256),
            fallback_cache: HashMap::with_capacity(256),
            fallback_fast: Box::new([(u64::MAX, None); 1024]),
            coverage_cache: Box::new([(u64::MAX, false); 2048]),
            scratch_shaped: Vec::with_capacity(16),
        };
        engine.load_initial_fonts();
        engine.recompute_metrics(font_size_pt, scale_factor);
        engine.refresh_programming_ligatures();
        engine
    }

    /// Whether the loaded primary monospace face substitutes ASCII operator
    /// sequences (`->`, `!=`, `==`, `<=`, `>=`, `=>`, `::`) via OpenType
    /// `calt`/`liga`.
    #[inline]
    pub(crate) fn has_programming_ligatures(&self) -> bool {
        self.has_programming_ligatures
    }

    /// Probe the loaded primary Regular face once to see if enabling OpenType
    /// `calt`/`liga` alters common coding-operator sequences.
    fn refresh_programming_ligatures(&mut self) {
        self.has_programming_ligatures = false;
        let Some(font_idx) = self.primary[FontStyle::Regular.index()].0 else {
            return;
        };
        let Some(face) = self
            .fonts
            .get_mut(usize::from(font_idx))
            .and_then(|f| f.shaper_face())
        else {
            return;
        };
        const PROBE: &str = "-> != == <= >= => ::";
        let px = self.metrics.font_size_px.max(12.0);
        let mut with_lig = Vec::with_capacity(PROBE.len());
        let mut without_lig = Vec::with_capacity(PROBE.len());
        self.shaper.shape(
            face,
            PROBE,
            Some("Latn"),
            Direction::Ltr,
            px,
            true,
            &mut with_lig,
        );
        self.shaper.shape(
            face,
            PROBE,
            Some("Latn"),
            Direction::Ltr,
            px,
            false,
            &mut without_lig,
        );
        self.has_programming_ligatures = with_lig.len() != without_lig.len()
            || with_lig
                .iter()
                .zip(without_lig.iter())
                .any(|(a, b)| a.glyph_id != b.glyph_id);
    }

    /// Synchronize cached glyph coordinates against `atlas`; invalidates lookup caches
    /// if the shared atlas has been cleared or evicted since the last frame.
    #[inline]
    pub(crate) fn sync_atlas(&mut self, atlas: &GlyphAtlas) {
        let cc = atlas.clear_count();
        if self.atlas_clear_count != cc {
            self.atlas_clear_count = cc;
            self.clear_caches();
        }
    }

    #[inline]
    pub fn metrics(&self) -> CellMetrics {
        self.metrics
    }

    #[inline]
    pub fn loaded_font_count(&self) -> usize {
        self.fonts.len()
    }

    /// Paths and byte sizes of the font files the engine has chosen as a primary
    /// or fallback face, sorted by path.
    ///
    /// Rendered pixels depend on these files, so the golden-image harness records
    /// them to tell one machine's references from another's. Faces merely examined
    /// during a fallback scan are left out: they never reach the rasterizer.
    pub fn active_font_files(&self) -> Vec<(std::path::PathBuf, u64)> {
        let chosen: Vec<u16> = self
            .primary
            .iter()
            .filter_map(|&(idx, _)| idx)
            .chain(self.fallbacks.iter().copied())
            .collect();
        let mut out: Vec<_> = self
            .id_to_font
            .iter()
            .filter(|(_, idx)| chosen.contains(idx))
            .filter_map(|(id, _)| match &self.db.face(*id)?.source {
                fontdb::Source::File(path) => {
                    let len = std::fs::metadata(path).map(|m| m.len()).unwrap_or(0);
                    Some((path.clone(), len))
                }
                _ => None,
            })
            .collect();
        // Include curated fallback files present on disk (stat only, without loading them)
        // so lazy fallback loading keeps the host font fingerprint stable.
        for &(p, _) in FAST_FALLBACK_PATHS {
            let path = Path::new(p);
            if let Ok(meta) = std::fs::metadata(path) {
                out.push((path.to_path_buf(), meta.len()));
            }
        }
        out.sort();
        out.dedup();
        out
    }

    /// Update font size / DPI scale and invalidate glyph lookup caches.
    pub fn set_size(&mut self, font_size_pt: f32, scale_factor: f32) {
        self.recompute_metrics(font_size_pt, scale_factor);
        self.clear_caches();
    }

    /// Clear shaped-glyph lookup caches (call when [`GlyphAtlas`] is cleared).
    pub fn clear_caches(&mut self) {
        self.ascii_cache = [[None; 96]; 4];
        self.cluster_cache.clear();
        self.cache_generation = self.cache_generation.wrapping_add(1);
    }

    #[inline]
    pub(crate) fn cache_generation(&self) -> u64 {
        self.cache_generation
    }

    #[inline]
    pub(crate) fn engine_id(&self) -> u16 {
        self.engine_id
    }

    fn has_family(&self, name: &str) -> bool {
        self.db
            .query(&Query {
                families: &[Family::Name(name)],
                ..Query::default()
            })
            .is_some()
    }

    fn load_initial_fonts(&mut self) {
        if let Some(req) = self.requested_family.clone() {
            // Fast path: check curated system monospace files first (SF Mono, Menlo, Monaco)
            // before scanning user directories or the full system font catalog.
            for p in FAST_MONO_PATHS {
                let path = Path::new(p);
                if path.exists() {
                    let _ = self.db.load_font_file(path);
                }
            }
            if !self.has_family(&req) {
                #[cfg(target_os = "macos")]
                {
                    if let Ok(home) = std::env::var("HOME") {
                        let user_fonts = Path::new(&home).join("Library/Fonts");
                        if user_fonts.is_dir() {
                            self.db.load_fonts_dir(user_fonts);
                        }
                    }
                    let local_fonts = Path::new("/Library/Fonts");
                    if !self.has_family(&req) && local_fonts.is_dir() {
                        self.db.load_fonts_dir(local_fonts);
                    }
                }
                if !self.has_family(&req) {
                    self.ensure_system_fonts_loaded();
                }
            }
        } else {
            // Fast path: on macOS `Menlo.ttc` packs Regular/Bold/Italic/BoldItalic
            // in one file and is the first `PREFERRED_MONO_FAMILIES` match; only
            // load the other curated mono files if it is missing.
            #[cfg(target_os = "macos")]
            let primary_batch: &[&str] = &["/System/Library/Fonts/Menlo.ttc"];
            #[cfg(not(target_os = "macos"))]
            let primary_batch = FAST_MONO_PATHS;

            for p in primary_batch {
                let path = Path::new(p);
                if path.exists() {
                    let _ = self.db.load_font_file(path);
                }
            }
            if self.db.is_empty() {
                for p in FAST_MONO_PATHS {
                    let path = Path::new(p);
                    if path.exists() {
                        let _ = self.db.load_font_file(path);
                    }
                }
            }
            if self.db.is_empty() {
                self.ensure_system_fonts_loaded();
            }
        }
        self.resolve_primary();
    }

    /// Lazily load a single curated fallback slot from `FAST_FALLBACK_PATHS` on demand.
    fn load_fallback_slot(&mut self, slot: usize) -> Option<u16> {
        match self.fallback_slots[slot] {
            FallbackSlot::Loaded(idx) => return Some(idx),
            FallbackSlot::Missing => return None,
            FallbackSlot::Unloaded => {}
        }

        let (p, is_emoji) = FAST_FALLBACK_PATHS[slot];
        let path = Path::new(p);
        if !path.exists() {
            self.fallback_slots[slot] = FallbackSlot::Missing;
            return None;
        }

        let _ = self.db.load_font_file(path);
        // Pick the regular-weight upright face from this file so TTC
        // collections (e.g. GeezaPro, Kohinoor, Hiragino) choose Regular
        // deterministically regardless of internal dot-prefixed family names.
        let best_id = self
            .db
            .faces()
            .filter(|f| matches!(&f.source, fontdb::Source::File(fp) if fp == path))
            .min_by_key(|f| {
                let italic_pen = u32::from(f.style != DbStyle::Normal);
                let weight_pen = f.weight.0.abs_diff(Weight::NORMAL.0) as u32;
                (italic_pen, weight_pen, f.index)
            })
            .map(|f| f.id);

        if let Some(id) = best_id
            && let Some(idx) = self.load_face_by_id(id, is_emoji)
        {
            self.fallback_slots[slot] = FallbackSlot::Loaded(idx);
            Some(idx)
        } else {
            self.fallback_slots[slot] = FallbackSlot::Missing;
            None
        }
    }

    fn ensure_system_fonts_loaded(&mut self) {
        if self.system_fonts_loaded {
            return;
        }
        self.db.load_system_fonts();
        self.system_fonts_loaded = true;
    }

    fn resolve_primary(&mut self) {
        // Choose primary family name (exact first, then normalized family / PostScript match).
        let mut chosen_family: Option<String> = None;
        if let Some(ref req) = self.requested_family {
            if self
                .db
                .query(&Query {
                    families: &[Family::Name(req)],
                    ..Query::default()
                })
                .is_some()
            {
                chosen_family = Some(req.clone());
            } else if let Some(matched) = self.find_matching_family(req) {
                chosen_family = Some(matched);
            }
        }
        if chosen_family.is_none() {
            for &name in PREFERRED_MONO_FAMILIES {
                if self
                    .db
                    .query(&Query {
                        families: &[Family::Name(name)],
                        ..Query::default()
                    })
                    .is_some()
                {
                    chosen_family = Some(name.to_owned());
                    break;
                }
            }
        }

        let styles = [
            (FontStyle::Regular, Weight::NORMAL, DbStyle::Normal),
            (FontStyle::Bold, Weight::BOLD, DbStyle::Normal),
            (FontStyle::Italic, Weight::NORMAL, DbStyle::Italic),
            (FontStyle::BoldItalic, Weight::BOLD, DbStyle::Italic),
        ];

        for (style, weight, db_style) in styles {
            let fam_list: Vec<Family<'_>> = match &chosen_family {
                Some(name) => vec![Family::Name(name), Family::Monospace, Family::SansSerif],
                None => vec![Family::Monospace, Family::SansSerif],
            };
            let id = self
                .db
                .query(&Query {
                    families: &fam_list,
                    weight,
                    style: db_style,
                    ..Query::default()
                })
                .or_else(|| {
                    self.db.query(&Query {
                        families: &fam_list,
                        ..Query::default()
                    })
                });
            if let Some(face_id) = id {
                let face_weight = self
                    .db
                    .face(face_id)
                    .map(|f| f.weight.0)
                    .unwrap_or(Weight::NORMAL.0);
                let synth_bold = style.is_bold() && face_weight < 600;
                let idx = self.load_face_by_id(face_id, false);
                self.primary[style.index()] = (idx, synth_bold);
            }
        }
    }

    /// Resolves a user-specified font family name even when spacing, hyphens,
    /// underscores, or PostScript naming differs from the OpenType family name
    /// (e.g. `"JetBrainsMono NerdFontMono"` -> `"JetBrainsMono Nerd Font Mono"`).
    fn find_matching_family(&self, requested: &str) -> Option<String> {
        let norm_req = normalize_font_name(requested);
        if norm_req.is_empty() {
            return None;
        }
        let norm_req_no_regular = norm_req.strip_suffix("regular").unwrap_or(&norm_req);

        let mut best: Option<(u8, u32, String)> = None;
        for face in self.db.faces() {
            let Some((canonical, _)) = face.families.first() else {
                continue;
            };
            let italic_pen = u32::from(face.style != DbStyle::Normal);
            let weight_pen = face.weight.0.abs_diff(Weight::NORMAL.0) as u32;
            let style_score = italic_pen * 10_000 + weight_pen;

            let rank = if face
                .families
                .iter()
                .any(|(name, _)| normalize_font_name(name) == norm_req)
            {
                Some(0u8)
            } else if !face.post_script_name.is_empty()
                && normalize_font_name(&face.post_script_name) == norm_req
            {
                Some(1u8)
            } else if norm_req_no_regular != norm_req
                && face
                    .families
                    .iter()
                    .any(|(name, _)| normalize_font_name(name) == norm_req_no_regular)
            {
                Some(2u8)
            } else if !face.post_script_name.is_empty()
                && normalize_font_name(&face.post_script_name)
                    .strip_suffix("regular")
                    .is_some_and(|ps| ps == norm_req_no_regular)
            {
                Some(3u8)
            } else {
                None
            };

            if let Some(rank) = rank {
                let replace = match &best {
                    None => true,
                    Some((best_rank, best_style, _)) => {
                        (rank, style_score) < (*best_rank, *best_style)
                    }
                };
                if replace {
                    best = Some((rank, style_score, canonical.clone()));
                }
            }
        }
        best.map(|(_, _, name)| name)
    }

    /// Loads top installed Nerd Font fallback faces so Nerd Font icons render
    /// even when the user's primary font is `SF Mono`, `Menlo`, or an older v2
    /// Nerd Font missing newer v3 PUA ranges.
    fn ensure_nerd_fallbacks_loaded(&mut self) {
        if self.nerd_fallbacks_loaded {
            return;
        }
        self.nerd_fallbacks_loaded = true;
        self.ensure_system_fonts_loaded();

        let mut per_family: HashMap<String, (u8, u32, ID)> = HashMap::new();
        for face in self.db.faces() {
            let Some((family, _)) = face.families.first() else {
                continue;
            };
            if !is_nerd_font_family(family) {
                continue;
            }
            let lower = family.to_ascii_lowercase();
            let tier = if lower.contains("symbols") && lower.contains("mono") {
                0u8
            } else if lower.contains("symbols") {
                1u8
            } else if lower.contains("mono") || lower.ends_with(" nfm") {
                2u8
            } else if !lower.contains("propo") {
                3u8
            } else {
                4u8
            };
            let style_score = u32::from(face.style != DbStyle::Normal) * 10_000
                + face.weight.0.abs_diff(Weight::NORMAL.0) as u32;
            let entry = per_family
                .entry(family.clone())
                .or_insert((tier, style_score, face.id));
            if (tier, style_score) < (entry.0, entry.1) {
                *entry = (tier, style_score, face.id);
            }
        }

        let mut ranked: Vec<(u8, u32, String, ID)> = per_family
            .into_iter()
            .map(|(name, (tier, style_score, id))| (tier, style_score, name, id))
            .collect();
        ranked.sort_by(|a, b| (a.0, a.1, &a.2).cmp(&(b.0, b.1, &b.2)));

        // Load up to 3 distinct Nerd Font families (e.g. Symbols Nerd Font +
        // recent Mono Nerd Fonts covering both v2 and v3 icon codepoints).
        let mut loaded = 0usize;
        for (_, _, _, id) in ranked {
            if let Some(idx) = self.load_face_by_id(id, false) {
                if !self.fallbacks.contains(&idx) {
                    self.fallbacks.push(idx);
                }
                loaded += 1;
                if loaded >= 3 {
                    break;
                }
            }
        }
    }

    /// Builds a deduplicated, prioritized list of system fallback faces (one
    /// best upright regular face per family: Nerd Fonts first, then monospace,
    /// then remaining system faces).
    fn ensure_db_fallback_ids(&mut self) {
        if self.db_fallback_ids.is_some() {
            return;
        }
        self.ensure_system_fonts_loaded();

        let mut per_family: HashMap<String, (u8, u32, ID)> = HashMap::new();
        for face in self.db.faces() {
            let Some((family, _)) = face.families.first() else {
                continue;
            };
            let tier = if is_nerd_font_family(family) {
                0u8
            } else if face.monospaced {
                1u8
            } else {
                2u8
            };
            let style_score = u32::from(face.style != DbStyle::Normal) * 10_000
                + face.weight.0.abs_diff(Weight::NORMAL.0) as u32;
            let entry = per_family
                .entry(family.clone())
                .or_insert((tier, style_score, face.id));
            if (tier, style_score) < (entry.0, entry.1) {
                *entry = (tier, style_score, face.id);
            }
        }

        let mut ranked: Vec<(u8, u32, String, ID)> = per_family
            .into_iter()
            .map(|(name, (tier, style_score, id))| (tier, style_score, name, id))
            .collect();
        ranked.sort_by(|a, b| (a.0, a.1, &a.2).cmp(&(b.0, b.1, &b.2)));
        self.db_fallback_ids = Some(ranked.into_iter().map(|(_, _, _, id)| id).collect());
    }

    fn load_face_by_id(&mut self, id: ID, is_color_emoji: bool) -> Option<u16> {
        if let Some(&idx) = self.id_to_font.get(&id) {
            return Some(idx);
        }
        let face = self.db.face(id)?;
        let index = face.index;
        let bytes: Arc<FontBytes> = match &face.source {
            fontdb::Source::Binary(b) => Arc::new(FontBytes::Owned(b.as_ref().as_ref().to_vec())),
            fontdb::Source::File(path) => {
                let file = File::open(path).ok()?;
                // SAFETY: System font files are read-only and immutable during process execution;
                // fall back to owned read if mmap fails.
                match unsafe { Mmap::map(&file) } {
                    Ok(mmap) => Arc::new(FontBytes::Mapped(mmap)),
                    Err(_) => Arc::new(FontBytes::Owned(std::fs::read(path).ok()?)),
                }
            }
            fontdb::Source::SharedFile(_, b) => {
                Arc::new(FontBytes::Owned(b.as_ref().as_ref().to_vec()))
            }
        };
        let loaded = LoadedFont::from_bytes(bytes, index, is_color_emoji)?;
        let idx = u16::try_from(self.fonts.len()).ok()?;
        self.fonts.push(loaded);
        self.id_to_font.insert(id, idx);
        Some(idx)
    }

    fn recompute_metrics(&mut self, font_size_pt: f32, scale_factor: f32) {
        let font_size_pt = font_size_pt.clamp(6.0, 96.0);
        let scale_factor = scale_factor.clamp(0.5, 4.0);
        let font_size_px = font_size_pt * scale_factor;

        let Some((Some(reg_idx), _)) = self.primary.first().copied() else {
            self.metrics = CellMetrics::fallback(font_size_pt, scale_factor);
            return;
        };
        let font = self.fonts[usize::from(reg_idx)].as_ref();
        let m = font.metrics(&[]).scale(font_size_px);

        // Measure advance of 'M' / '0' for exact monospace cell width.
        let glyph_m = font.charmap().map('M');
        let advance = if glyph_m != 0 {
            font.glyph_metrics(&[])
                .scale(font_size_px)
                .advance_width(glyph_m)
        } else {
            m.average_width.max(font_size_px * 0.6)
        };
        let width_px = advance.round().max(4.0);
        let ascent = m.ascent.ceil();
        let descent = m.descent.ceil();
        let leading = m.leading.ceil().max(0.0);
        let height_px = (ascent + descent + leading)
            .max(font_size_px.ceil())
            .max(8.0);
        let baseline_px = (ascent + leading * 0.5).round();
        let thickness = m.stroke_size.max(scale_factor).round().max(1.0);
        let underline_pos_px = (baseline_px - m.underline_offset)
            .round()
            .clamp(baseline_px + 1.0, (height_px - thickness).max(baseline_px));
        let strikeout_pos_px = (baseline_px - m.strikeout_offset)
            .round()
            .clamp(1.0, baseline_px);

        self.metrics = CellMetrics {
            font_size_pt,
            scale_factor,
            font_size_px,
            width_px,
            height_px,
            baseline_px,
            underline_pos_px,
            underline_thickness_px: thickness,
            strikeout_pos_px,
            strikeout_thickness_px: thickness,
        };
    }

    #[inline]
    fn size_q(&self) -> u16 {
        (self.metrics.font_size_px * 4.0)
            .round()
            .clamp(16.0, 65000.0) as u16
    }

    /// Fast-path lookup & rasterization for a printable ASCII character (`0x20..=0x7E`).
    pub fn rasterize_ascii(
        &mut self,
        byte: u8,
        style: FontStyle,
        atlas: &mut GlyphAtlas,
    ) -> CachedGlyph {
        if !(0x20..=0x7E).contains(&byte) || byte == b' ' {
            return CachedGlyph::empty();
        }
        let slot = usize::from(byte - 0x20);
        if let Some(cached) = self.ascii_cache[style.index()][slot] {
            return cached;
        }
        let (font_idx, synth_bold) = match self.primary[style.index()] {
            (Some(idx), sb) => (idx, sb),
            (None, _) => return CachedGlyph::empty(),
        };
        let gid = self.fonts[usize::from(font_idx)]
            .as_ref()
            .charmap()
            .map(char::from(byte));
        if gid == 0 {
            let empty = CachedGlyph::empty();
            self.ascii_cache[style.index()][slot] = Some(empty);
            return empty;
        }
        let cached = self.rasterize_glyph(font_idx, gid, synth_bold, false, false, atlas);
        self.ascii_cache[style.index()][slot] = Some(cached);
        cached
    }

    /// Shape and rasterize an arbitrary Unicode cluster (single char, CJK, combining
    /// marks, ZWJ color emoji, etc.).
    pub fn shape_cluster(
        &mut self,
        text: &str,
        style: FontStyle,
        wide: bool,
        atlas: &mut GlyphAtlas,
    ) -> &[PositionedGlyph] {
        // Check cache first via temporary key.
        let key = ClusterCacheKey {
            style,
            wide,
            text: text.to_owned(),
        };
        if !self.cluster_cache.contains_key(&key) {
            let glyphs = self.shape_cluster_uncached(text, style, wide, atlas);
            self.cluster_cache.insert(key.clone(), glyphs);
        }
        &self.cluster_cache[&key]
    }

    fn shape_cluster_uncached(
        &mut self,
        text: &str,
        style: FontStyle,
        wide: bool,
        atlas: &mut GlyphAtlas,
    ) -> Vec<PositionedGlyph> {
        let Some(first_char) = text.chars().next() else {
            return Vec::new();
        };
        let prefer_emoji = is_likely_emoji(text);
        let (font_idx, synth_bold) =
            match self.select_font_for_char(first_char, style, prefer_emoji) {
                Some(found) => found,
                None => return Vec::new(),
            };

        let is_color_emoji = self.fonts[usize::from(font_idx)].is_color_emoji;
        let constrain_icon =
            is_nerd_font_codepoint(first_char) && !crate::builtin::is_builtin(first_char as u32);
        let mut shaped = std::mem::take(&mut self.scratch_shaped);
        self.shape_run_into(font_idx, text, None, Direction::Ltr, true, &mut shaped);

        let mut out = Vec::with_capacity(shaped.len());
        let mut pen_x = 0.0f32;
        for g in &shaped {
            if g.glyph_id == 0 {
                continue;
            }
            let cached = self.rasterize_glyph(
                font_idx,
                g.glyph_id,
                synth_bold && !is_color_emoji,
                wide,
                constrain_icon,
                atlas,
            );
            out.push(PositionedGlyph {
                cached,
                x_offset: pen_x + g.x_offset,
                y_offset: g.y_offset,
            });
            pen_x += g.x_advance;
        }
        self.scratch_shaped = shaped;
        out
    }

    /// Shape a single-font, single-direction run into `out` via the internal shaper.
    pub(crate) fn shape_run_into(
        &mut self,
        font_idx: u16,
        text: &str,
        script_tag: Option<&str>,
        direction: Direction,
        enable_ligatures: bool,
        out: &mut Vec<ShapedGlyph>,
    ) {
        out.clear();
        let Some(face) = self
            .fonts
            .get_mut(usize::from(font_idx))
            .and_then(|f| f.shaper_face())
        else {
            return;
        };
        self.shaper.shape(
            face,
            text,
            script_tag,
            direction,
            self.metrics.font_size_px,
            enable_ligatures,
            out,
        );
    }

    #[inline]
    pub(crate) fn face_has_glyph(&mut self, font_idx: u16, ch: char) -> bool {
        let key = (u64::from(font_idx) << 32) | u64::from(ch as u32);
        let slot = ((key.wrapping_mul(0x9E37_79B9_7F4A_7C15)) >> 53) as usize;
        let entry = &mut self.coverage_cache[slot];
        if entry.0 == key {
            return entry.1;
        }
        let has = self
            .fonts
            .get(usize::from(font_idx))
            .is_some_and(|f| f.has_glyph(ch));
        *entry = (key, has);
        has
    }

    #[inline]
    pub(crate) fn face_is_color_emoji(&self, font_idx: u16) -> bool {
        self.fonts
            .get(usize::from(font_idx))
            .is_some_and(|f| f.is_color_emoji)
    }

    #[inline]
    pub(crate) fn primary_font_idx(&self, style: FontStyle) -> Option<u16> {
        self.primary[style.index()].0
    }

    pub(crate) fn rasterize_shaped_glyph(
        &mut self,
        font_idx: u16,
        glyph_id: u16,
        synthetic_bold: bool,
        wide: bool,
        constrain_icon: bool,
        atlas: &mut GlyphAtlas,
    ) -> CachedGlyph {
        self.rasterize_glyph(
            font_idx,
            glyph_id,
            synthetic_bold,
            wide,
            constrain_icon,
            atlas,
        )
    }

    pub(crate) fn select_font_for_char(
        &mut self,
        ch: char,
        style: FontStyle,
        prefer_emoji: bool,
    ) -> Option<(u16, bool)> {
        let fast_key =
            (u64::from(ch as u32) << 4) | ((style as u64) << 1) | u64::from(prefer_emoji);
        let slot = ((fast_key.wrapping_mul(0x9E37_79B9_7F4A_7C15)) >> 54) as usize;
        if self.fallback_fast[slot].0 == fast_key {
            return self.fallback_fast[slot].1;
        }
        let cache_key = (ch, style, prefer_emoji);
        let found = if let Some(&cached) = self.fallback_cache.get(&cache_key) {
            cached
        } else {
            let f = self.select_font_for_char_uncached(ch, style, prefer_emoji);
            self.fallback_cache.insert(cache_key, f);
            f
        };
        self.fallback_fast[slot] = (fast_key, found);
        found
    }

    fn select_font_for_char_uncached(
        &mut self,
        ch: char,
        style: FontStyle,
        prefer_emoji: bool,
    ) -> Option<(u16, bool)> {
        if prefer_emoji {
            for (slot, &(_, is_emoji)) in FAST_FALLBACK_PATHS.iter().enumerate() {
                if !is_emoji {
                    continue;
                }
                if let Some(idx) = self.load_fallback_slot(slot)
                    && self.fonts[usize::from(idx)].has_glyph(ch)
                {
                    if !self.fallbacks.contains(&idx) {
                        self.fallbacks.push(idx);
                    }
                    return Some((idx, false));
                }
            }
        }

        if let (Some(idx), synth_bold) = self.primary[style.index()]
            && self.fonts[usize::from(idx)].has_glyph(ch)
        {
            return Some((idx, synth_bold));
        }

        // Probe non-emoji curated fallbacks lazily in exact precedence order,
        // stopping at the first face that covers `ch` (never touching Apple Color
        // Emoji or PingFang/Arial Unicode unless actually needed).
        for (slot, &(_, is_emoji)) in FAST_FALLBACK_PATHS.iter().enumerate() {
            if is_emoji {
                continue;
            }
            if let Some(idx) = self.load_fallback_slot(slot)
                && self.fonts[usize::from(idx)].has_glyph(ch)
            {
                if !self.fallbacks.contains(&idx) {
                    self.fallbacks.push(idx);
                }
                return Some((idx, style.is_bold()));
            }
        }

        // If no non-emoji curated face covered `ch`, try curated emoji faces.
        if !prefer_emoji {
            for (slot, &(_, is_emoji)) in FAST_FALLBACK_PATHS.iter().enumerate() {
                if !is_emoji {
                    continue;
                }
                if let Some(idx) = self.load_fallback_slot(slot)
                    && self.fonts[usize::from(idx)].has_glyph(ch)
                {
                    if !self.fallbacks.contains(&idx) {
                        self.fallbacks.push(idx);
                    }
                    return Some((idx, false));
                }
            }
        }

        // Check any already-discovered extra system fallback faces before scanning.
        for &idx in &self.fallbacks {
            if self.fonts[usize::from(idx)].has_glyph(ch) {
                let synth_bold = style.is_bold() && !self.fonts[usize::from(idx)].is_color_emoji;
                return Some((idx, synth_bold));
            }
        }

        // Fast targeted Nerd Font fallback for PUA / power-symbol icons.
        if is_nerd_font_codepoint(ch) && !self.nerd_fallbacks_loaded {
            let prev_len = self.fallbacks.len();
            self.ensure_nerd_fallbacks_loaded();
            for &idx in &self.fallbacks[prev_len..] {
                if self.fonts[usize::from(idx)].has_glyph(ch) {
                    let synth_bold =
                        style.is_bold() && !self.fonts[usize::from(idx)].is_color_emoji;
                    return Some((idx, synth_bold));
                }
            }
        }

        // Lazy full system font fallback scan (runs even if `load_system_fonts`
        // was already triggered at startup by a custom `requested_family`).
        self.ensure_db_fallback_ids();
        let candidate_count = self.db_fallback_ids.as_ref().map_or(0, Vec::len);
        for i in 0..candidate_count {
            let id = self.db_fallback_ids.as_ref().unwrap()[i];
            if let Some(&idx) = self.id_to_font.get(&id) {
                if self.fonts[usize::from(idx)].has_glyph(ch) {
                    if !self.fallbacks.contains(&idx) {
                        self.fallbacks.push(idx);
                    }
                    let is_emoji = self.fonts[usize::from(idx)].is_color_emoji;
                    return Some((idx, style.is_bold() && !is_emoji));
                }
                continue;
            }
            let is_emoji = self
                .db
                .face(id)
                .is_some_and(|f| f.families.iter().any(|(n, _)| n.contains("Emoji")));
            if let Some(idx) = self.load_face_by_id(id, is_emoji)
                && self.fonts[usize::from(idx)].has_glyph(ch)
            {
                if !self.fallbacks.contains(&idx) {
                    self.fallbacks.push(idx);
                }
                return Some((idx, style.is_bold() && !is_emoji));
            }
        }

        None
    }

    fn rasterize_glyph(
        &mut self,
        font_idx: u16,
        glyph_id: u16,
        synthetic_bold: bool,
        wide: bool,
        constrain_icon: bool,
        atlas: &mut GlyphAtlas,
    ) -> CachedGlyph {
        let size_q = self.size_q();
        let key = GlyphKey {
            engine_id: self.engine_id,
            font_idx,
            glyph_id,
            size_q,
            synthetic_bold,
        };
        if let Some(cached) = atlas.get(&key) {
            return cached;
        }

        let font = self.fonts[usize::from(font_idx)].as_ref();
        let px = self.metrics.font_size_px;
        let mut scaler = self.scale_ctx.builder(font).size(px).hint(true).build();

        let mut render = Render::new(&[
            Source::ColorBitmap(StrikeWith::BestFit),
            Source::ColorOutline(0),
            Source::Bitmap(StrikeWith::BestFit),
            Source::Outline,
        ]);
        if synthetic_bold {
            render.embolden((px * 0.04).max(0.5));
        }

        let Some(image) = render.render(&mut scaler, glyph_id) else {
            return atlas.insert(
                key,
                GlyphBitmap {
                    kind: AtlasKind::Mask,
                    left: 0,
                    top: 0,
                    width: 0,
                    height: 0,
                    pixels: &[],
                },
            );
        };

        let w = image.placement.width;
        let h = image.placement.height;
        if w == 0 || h == 0 {
            return atlas.insert(
                key,
                GlyphBitmap {
                    kind: AtlasKind::Mask,
                    left: 0,
                    top: 0,
                    width: 0,
                    height: 0,
                    pixels: &[],
                },
            );
        }

        match image.content {
            Content::Mask => self.insert_mask_glyph(
                key,
                &image.data,
                w,
                h,
                image.placement.left,
                image.placement.top,
                wide,
                constrain_icon,
                atlas,
            ),
            Content::Color => {
                // Clamp oversized bitmap strikes (e.g. Apple Color Emoji sbix) to fit cell bounds.
                let max_w = if wide {
                    (self.metrics.width_px * 2.0).round() as u32
                } else {
                    (self.metrics.width_px * 1.5).round() as u32
                }
                .max(8);
                let max_h = self.metrics.height_px.round().max(8.0) as u32;
                if w > max_w || h > max_h {
                    let scale = (max_w as f32 / w as f32).min(max_h as f32 / h as f32);
                    let nw = ((w as f32) * scale).round().max(1.0) as u32;
                    let nh = ((h as f32) * scale).round().max(1.0) as u32;
                    let resized = downscale_rgba(&image.data, w, h, nw, nh);
                    let top = ((self.metrics.baseline_px
                        - (self.metrics.height_px - nh as f32) * 0.5)
                        .round()) as i32;
                    let left = ((max_w.saturating_sub(nw)) / 2) as i32;
                    atlas.insert(
                        key,
                        GlyphBitmap {
                            kind: AtlasKind::Color,
                            left,
                            top,
                            width: nw,
                            height: nh,
                            pixels: &resized,
                        },
                    )
                } else {
                    atlas.insert(
                        key,
                        GlyphBitmap {
                            kind: AtlasKind::Color,
                            left: image.placement.left,
                            top: image.placement.top,
                            width: w,
                            height: h,
                            pixels: &image.data,
                        },
                    )
                }
            }
            Content::SubpixelMask => {
                // Fold RGB subpixel mask to grayscale alpha for background-independent blending.
                let mut mask = Vec::with_capacity((w * h) as usize);
                for rgb in image.data.as_chunks::<3>().0 {
                    let avg =
                        ((u16::from(rgb[0]) + u16::from(rgb[1]) + u16::from(rgb[2])) / 3) as u8;
                    mask.push(avg);
                }
                self.insert_mask_glyph(
                    key,
                    &mask,
                    w,
                    h,
                    image.placement.left,
                    image.placement.top,
                    wide,
                    constrain_icon,
                    atlas,
                )
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn insert_mask_glyph(
        &self,
        key: GlyphKey,
        pixels: &[u8],
        w: u32,
        h: u32,
        left: i32,
        top: i32,
        wide: bool,
        constrain_icon: bool,
        atlas: &mut GlyphAtlas,
    ) -> CachedGlyph {
        if constrain_icon {
            // Ghostty-style cell-box constraint for oversized monochrome Nerd
            // Font / PUA icons: preserve native hinted pixels when the icon
            // already fits, and uniformly scale + center icons that overflow
            // the primary font's cell box.
            let cell_w = self.metrics.width_px * if wide { 2.0 } else { 1.0 };
            let max_w = (self.metrics.width_px * if wide { 2.0 } else { 1.25 })
                .round()
                .max(8.0) as u32;
            let max_h = self.metrics.height_px.round().max(8.0) as u32;
            if w > max_w || h > max_h {
                let scale = (max_w as f32 / w as f32).min(max_h as f32 / h as f32);
                let nw = ((w as f32) * scale).round().max(1.0) as u32;
                let nh = ((h as f32) * scale).round().max(1.0) as u32;
                let resized = downscale_mask(pixels, w, h, nw, nh);
                let centered_top = (self.metrics.baseline_px
                    - (self.metrics.height_px - nh as f32) * 0.5)
                    .round() as i32;
                let centered_left = ((cell_w - nw as f32) * 0.5).round() as i32;
                return atlas.insert(
                    key,
                    GlyphBitmap {
                        kind: AtlasKind::Mask,
                        left: centered_left,
                        top: centered_top,
                        width: nw,
                        height: nh,
                        pixels: &resized,
                    },
                );
            }
        }
        atlas.insert(
            key,
            GlyphBitmap {
                kind: AtlasKind::Mask,
                left,
                top,
                width: w,
                height: h,
                pixels,
            },
        )
    }
}

pub(crate) fn normalize_font_name(name: &str) -> String {
    name.chars()
        .filter(|c| !matches!(c, ' ' | '-' | '_'))
        .map(|c| c.to_ascii_lowercase())
        .collect()
}

pub(crate) fn is_nerd_font_family(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    lower.contains("nerd")
        || lower.ends_with(" nf")
        || lower.ends_with(" nfm")
        || lower.ends_with(" nfp")
        || lower.contains(" nf ")
        || lower.contains(" nfm ")
        || lower.contains(" nfp ")
}

pub(crate) fn is_nerd_font_codepoint(ch: char) -> bool {
    let cp = ch as u32;
    (0xE000..=0xF8FF).contains(&cp)
        || (0xF0000..=0xFFFFD).contains(&cp)
        || (0x100000..=0x10FFFD).contains(&cp)
        || (0x23FB..=0x23FE).contains(&cp)
        || cp == 0x2B58
}

/// Determine whether a grapheme cluster should prefer color emoji presentation
/// per Unicode UTS #51 (matching Ghostty `vt-1.1.0`):
/// - Explicit `VS15` (`U+FE0E`) forces monochrome text presentation.
/// - Explicit `VS16` (`U+FE0F`), keycap (`U+20E3`), skin-tone modifiers
///   (`U+1F3FB..=U+1F3FF`), and Regional Indicators (`U+1F1E6..=U+1F1FF`)
///   request color emoji presentation.
/// - Bare symbols in `U+2300..=U+23FF`, `U+2600..=U+27BF`, `U+2B00..=U+2BFF`,
///   and `U+1F300..=U+1FAFF` prefer emoji only when their default Unicode
///   `Emoji_Presentation` is wide (`codepoint_width == 2`), keeping text-default
///   symbols (`✓`, `✗`, `★`, `♥`, `⚠`, `✂`, etc.) monochrome and foreground-tinted.
/// - `ZWJ` (`U+200D`) triggers emoji only alongside an emoji/pictographic base
///   (never on Arabic or Indic script joiners).
pub(crate) fn is_likely_emoji(text: &str) -> bool {
    let mut has_vs15 = false;
    let mut has_vs16_or_mod = false;
    let mut has_zwj = false;
    let mut has_pictographic = false;
    let mut has_default_emoji = false;

    for ch in text.chars() {
        let cp = ch as u32;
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

    if has_vs15 {
        return false;
    }
    has_vs16_or_mod || has_default_emoji || (has_zwj && has_pictographic)
}

/// Simple box/area downscaler for oversized monochrome icon alpha masks.
fn downscale_mask(src: &[u8], sw: u32, sh: u32, dw: u32, dh: u32) -> Vec<u8> {
    let mut dst = vec![0u8; (dw * dh) as usize];
    for dy in 0..dh {
        let sy0 = (dy * sh) / dh;
        let sy1 = (((dy + 1) * sh) / dh).max(sy0 + 1).min(sh);
        for dx in 0..dw {
            let sx0 = (dx * sw) / dw;
            let sx1 = (((dx + 1) * sw) / dw).max(sx0 + 1).min(sw);
            let mut sum = 0u32;
            let mut count = 0u32;
            for sy in sy0..sy1 {
                for sx in sx0..sx1 {
                    sum += u32::from(src[(sy * sw + sx) as usize]);
                    count += 1;
                }
            }
            dst[(dy * dw + dx) as usize] = (sum / count.max(1)) as u8;
        }
    }
    dst
}

/// Simple box/bilinear RGBA downscaler for oversized bitmap emoji strikes.
fn downscale_rgba(src: &[u8], sw: u32, sh: u32, dw: u32, dh: u32) -> Vec<u8> {
    let mut dst = vec![0u8; (dw * dh * 4) as usize];
    for dy in 0..dh {
        let sy0 = (dy * sh) / dh;
        let sy1 = (((dy + 1) * sh) / dh).max(sy0 + 1).min(sh);
        for dx in 0..dw {
            let sx0 = (dx * sw) / dw;
            let sx1 = (((dx + 1) * sw) / dw).max(sx0 + 1).min(sw);
            let mut r = 0u32;
            let mut g = 0u32;
            let mut b = 0u32;
            let mut a = 0u32;
            let mut count = 0u32;
            for sy in sy0..sy1 {
                for sx in sx0..sx1 {
                    let off = ((sy * sw + sx) * 4) as usize;
                    r += u32::from(src[off]);
                    g += u32::from(src[off + 1]);
                    b += u32::from(src[off + 2]);
                    a += u32::from(src[off + 3]);
                    count += 1;
                }
            }
            let doff = ((dy * dw + dx) * 4) as usize;
            let c = count.max(1);
            dst[doff] = (r / c) as u8;
            dst[doff + 1] = (g / c) as u8;
            dst[doff + 2] = (b / c) as u8;
            dst[doff + 3] = (a / c) as u8;
        }
    }
    dst
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn loads_monospace_and_rasterizes_ascii() {
        let mut engine = FontEngine::new(14.0, 2.0, None);
        let m = engine.metrics();
        assert!(m.width_px >= 4.0);
        assert!(m.height_px >= 8.0);
        assert!(m.baseline_px > 0.0 && m.baseline_px <= m.height_px);

        let mut atlas = GlyphAtlas::new();
        if engine.loaded_font_count() > 0 {
            let g = engine.rasterize_ascii(b'A', FontStyle::Regular, &mut atlas);
            assert!(g.width > 0 && g.height > 0);
            assert_eq!(g.kind, AtlasKind::Mask);
            // Second call hits fast ASCII cache without growing atlas.
            let len_before = atlas.len();
            let g2 = engine.rasterize_ascii(b'A', FontStyle::Regular, &mut atlas);
            assert_eq!(g, g2);
            assert_eq!(atlas.len(), len_before);
        }
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn rasterizes_color_emoji_on_macos() {
        let mut engine = FontEngine::new(14.0, 2.0, None);
        let mut atlas = GlyphAtlas::new();
        let glyphs = engine.shape_cluster("🦀", FontStyle::Regular, true, &mut atlas);
        assert!(!glyphs.is_empty(), "expected crab emoji to shape");
        assert_eq!(glyphs[0].cached.kind, AtlasKind::Color);
        assert!(glyphs[0].cached.width > 0 && glyphs[0].cached.height > 0);
    }

    #[test]
    fn normalizes_family_names_and_detects_nerd_fonts() {
        assert_eq!(
            normalize_font_name("JetBrainsMono NerdFontMono"),
            normalize_font_name("JetBrainsMono Nerd Font Mono")
        );
        assert_eq!(
            normalize_font_name("Hack-Nerd_Font"),
            normalize_font_name("Hack Nerd Font")
        );
        assert!(is_nerd_font_family("JetBrainsMono Nerd Font Mono"));
        assert!(is_nerd_font_family("JetBrainsMono NF"));
        assert!(!is_nerd_font_family("SF Mono"));
        assert!(is_nerd_font_codepoint('\u{E0A0}'));
        assert!(is_nerd_font_codepoint('\u{F07B}'));
        assert!(is_nerd_font_codepoint('\u{F0214}'));
        assert!(!is_nerd_font_codepoint('A'));
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn resolves_spacing_variant_family_and_falls_back_to_installed_nerd_fonts() {
        // Requesting a spacing-insensitive family name like `"SFMono"` resolves SF Mono.
        let mut sf_engine = FontEngine::new(14.0, 2.0, Some("SFMono"));
        let mut atlas = GlyphAtlas::new();
        let g = sf_engine.rasterize_ascii(b'A', FontStyle::Regular, &mut atlas);
        assert!(g.width > 0 && g.height > 0);

        // If any Nerd Font is installed on this host, fallback must locate and
        // rasterize Nerd Font PUA glyphs even when primary is SF Mono and even
        // though `system_fonts_loaded` was already set by `requested_family`.
        let has_any_nerd_font = sf_engine
            .db
            .faces()
            .any(|f| f.families.iter().any(|(n, _)| is_nerd_font_family(n)));
        if has_any_nerd_font {
            let branch = sf_engine.shape_cluster("\u{E0A0}", FontStyle::Regular, false, &mut atlas);
            assert!(
                !branch.is_empty() && branch[0].cached.width > 0,
                "expected Nerd Font git branch glyph U+E0A0 to rasterize via fallback"
            );
            let folder = sf_engine.shape_cluster("\u{F07B}", FontStyle::Regular, false, &mut atlas);
            assert!(
                !folder.is_empty() && folder[0].cached.width > 0,
                "expected Nerd Font folder glyph U+F07B to rasterize via fallback"
            );
        }
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn lazy_fallbacks_and_explicit_menlo_avoid_eager_scans() {
        // Requesting Menlo explicitly must resolve via FAST_MONO_PATHS without scanning
        // the entire system font catalog.
        let engine = FontEngine::new(13.0, 2.0, Some("Menlo"));
        assert!(!engine.system_fonts_loaded);
        assert!(engine.loaded_font_count() <= 4);

        // Selecting an Arabic character must not load Apple Color Emoji or scan system fonts.
        let mut lazy = FontEngine::new(13.0, 2.0, None);
        assert_eq!(lazy.fallbacks.len(), 0);
        let chosen = lazy.select_font_for_char('م', FontStyle::Regular, false);
        assert!(chosen.is_some());
        assert!(!lazy.system_fonts_loaded);
        assert!(
            !lazy.fonts.iter().any(|f| f.is_color_emoji),
            "Arabic lookup must not eagerly load Apple Color Emoji"
        );
    }

    #[test]
    fn constrains_oversized_monochrome_nerd_font_icons_to_cell_box() {
        let engine = FontEngine::new(14.0, 2.0, None);
        let mut atlas = GlyphAtlas::new();
        let m = engine.metrics();
        let max_w = (m.width_px * 1.25).round().max(8.0) as u32;
        let max_h = m.height_px.round().max(8.0) as u32;

        // Oversized 80x80 monochrome icon must be uniformly scaled to fit within
        // `max_w x max_h` when `constrain_icon` is true.
        let big = vec![255u8; 80 * 80];
        let key_icon = GlyphKey {
            engine_id: 99,
            font_idx: 0,
            glyph_id: 1,
            size_q: 112,
            synthetic_bold: false,
        };
        let constrained =
            engine.insert_mask_glyph(key_icon, &big, 80, 80, 0, 70, false, true, &mut atlas);
        assert!(constrained.width <= max_w && constrained.width > 0);
        assert!(constrained.height <= max_h && constrained.height > 0);
        assert_eq!(constrained.kind, AtlasKind::Mask);

        // Normal-sized icon that already fits stays at its exact native dimensions.
        let small = vec![200u8; 8 * 8];
        let key_small = GlyphKey {
            engine_id: 99,
            font_idx: 0,
            glyph_id: 2,
            size_q: 112,
            synthetic_bold: false,
        };
        let native =
            engine.insert_mask_glyph(key_small, &small, 8, 8, 2, 10, false, true, &mut atlas);
        assert_eq!(
            (native.width, native.height, native.left, native.top),
            (8, 8, 2, 10)
        );
    }
}
