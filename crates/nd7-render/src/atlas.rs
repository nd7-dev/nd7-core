//! Dynamic shelf-packed glyph atlases (monochrome `R8` mask + color `RGBA8` emoji).
//!
//! Keeps a CPU backing store with dirty-upload tracking so newly rasterized
//! glyphs upload incrementally via `wgpu::Queue::write_texture`, while
//! allowing deterministic unit tests without a GPU.

use std::collections::HashMap;

/// Initial width/height of the monochrome mask atlas in pixels (256 KiB CPU + GPU).
/// Grows automatically on demand up to [`MAX_ATLAS_SIZE`].
pub const INITIAL_ATLAS_SIZE: u32 = 512;
/// Initial width/height of the RGBA color emoji atlas in pixels (16 KiB CPU + GPU).
/// Stays tiny until the first color emoji is rasterized, then grows on demand.
pub const INITIAL_COLOR_ATLAS_SIZE: u32 = 64;
/// Maximum width/height an atlas may grow to before evicting and resetting.
pub const MAX_ATLAS_SIZE: u32 = 4096;
/// 1px transparent gutter around each glyph to prevent bilinear bleed.
const GLYPH_PADDING: u32 = 1;

/// Lookup key for a cached rasterized glyph.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct GlyphKey {
    /// Identifies the `FontEngine` (or built-in cell geometry) that produced `font_idx`.
    /// Prevents collisions when multiple `FontEngine` instances share one [`GlyphAtlas`].
    pub engine_id: u16,
    /// Index into `FontEngine`'s loaded font table.
    pub font_idx: u16,
    /// Glyph ID within that font.
    pub glyph_id: u16,
    /// Font size in quarter-pixels (`round(px * 4.0)`).
    pub size_q: u16,
    /// Synthetic bold flag (when no true bold face is available).
    pub synthetic_bold: bool,
}

/// Which atlas texture a glyph lives in.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AtlasKind {
    /// Single-channel alpha mask (`R8Unorm`), tinted by foreground color in shader.
    Mask,
    /// Four-channel sRGB color bitmap (`Rgba8UnormSrgb`), e.g. Apple/Noto Color Emoji.
    Color,
}

/// Placement metrics and normalized UV coordinates of a cached glyph.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct CachedGlyph {
    pub kind: AtlasKind,
    /// Pixel offset from the cell's glyph origin to the left edge of the bitmap.
    pub left: i32,
    /// Pixel offset from the baseline upward to the top edge of the bitmap.
    pub top: i32,
    /// Bitmap width in pixels.
    pub width: u32,
    /// Bitmap height in pixels.
    pub height: u32,
    /// Atlas coordinates in pixels (converted to UVs against current atlas size at draw time).
    pub atlas_x: u32,
    pub atlas_y: u32,
}

impl CachedGlyph {
    /// Empty glyph (whitespace / zero-area control glyph).
    pub const fn empty() -> Self {
        Self {
            kind: AtlasKind::Mask,
            left: 0,
            top: 0,
            width: 0,
            height: 0,
            atlas_x: 0,
            atlas_y: 0,
        }
    }

    /// Compute normalized UV bounds `(u_min, v_min, u_max, v_max)` for an atlas of `atlas_size`.
    #[inline]
    pub fn uv(&self, atlas_size: u32) -> ([f32; 2], [f32; 2]) {
        let inv = 1.0 / (atlas_size as f32);
        let u0 = (self.atlas_x as f32) * inv;
        let v0 = (self.atlas_y as f32) * inv;
        let u1 = ((self.atlas_x + self.width) as f32) * inv;
        let v1 = ((self.atlas_y + self.height) as f32) * inv;
        ([u0, v0], [u1, v1])
    }
}

/// A single shelf-packed 2D texture atlas on the CPU.
pub struct TextureAtlas {
    size: u32,
    bytes_per_pixel: u32,
    pixels: Vec<u8>,
    cursor_x: u32,
    cursor_y: u32,
    shelf_height: u32,
    /// Generation bumped on resize or full clear so the GPU side recreates its texture.
    generation: u64,
    /// Whether `pixels` has modifications since the last GPU upload.
    dirty: bool,
    /// Dirty vertical band `[dirty_y_min, dirty_y_max)` for incremental uploads.
    dirty_y_min: u32,
    dirty_y_max: u32,
}

impl TextureAtlas {
    pub fn new(initial_size: u32, bytes_per_pixel: u32) -> Self {
        let size = initial_size.clamp(64, MAX_ATLAS_SIZE);
        let pixels = vec![0u8; (size * size * bytes_per_pixel) as usize];
        // Both CPU `pixels` and a freshly created `wgpu::Texture` start zero-initialized,
        // so there is nothing dirty to upload until the first glyph is blitted.
        Self {
            size,
            bytes_per_pixel,
            pixels,
            cursor_x: GLYPH_PADDING,
            cursor_y: GLYPH_PADDING,
            shelf_height: 0,
            generation: 1,
            dirty: false,
            dirty_y_min: size,
            dirty_y_max: 0,
        }
    }

    #[inline]
    pub fn size(&self) -> u32 {
        self.size
    }

    #[inline]
    pub fn bytes_per_pixel(&self) -> u32 {
        self.bytes_per_pixel
    }

    #[inline]
    pub fn generation(&self) -> u64 {
        self.generation
    }

    #[inline]
    pub fn pixels(&self) -> &[u8] {
        &self.pixels
    }

    #[inline]
    pub fn is_dirty(&self) -> bool {
        self.dirty
    }

    /// Return the dirty row span `[y_min, y_max)` if any writes happened since `clear_dirty`.
    #[inline]
    pub fn dirty_rows(&self) -> Option<(u32, u32)> {
        if self.dirty && self.dirty_y_min < self.dirty_y_max {
            Some((self.dirty_y_min, self.dirty_y_max))
        } else {
            None
        }
    }

    #[inline]
    pub fn clear_dirty(&mut self) {
        self.dirty = false;
        self.dirty_y_min = self.size;
        self.dirty_y_max = 0;
    }

    /// Clear all packed data, resetting cursors and bumping generation.
    pub fn reset(&mut self) {
        self.pixels.fill(0);
        self.cursor_x = GLYPH_PADDING;
        self.cursor_y = GLYPH_PADDING;
        self.shelf_height = 0;
        self.generation = self.generation.wrapping_add(1);
        self.dirty = true;
        self.dirty_y_min = 0;
        self.dirty_y_max = self.size;
    }

    /// Try to allocate `(width, height)` in the atlas, growing up to `MAX_ATLAS_SIZE`
    /// if needed. Returns `None` if the atlas is completely full at `MAX_ATLAS_SIZE`.
    pub fn allocate(&mut self, width: u32, height: u32, src: &[u8]) -> Option<(u32, u32)> {
        if width == 0 || height == 0 {
            return Some((0, 0));
        }
        let bpp = self.bytes_per_pixel;
        debug_assert_eq!(src.len(), (width * height * bpp) as usize);

        loop {
            if let Some((x, y)) = self.try_place(width, height) {
                self.blit(x, y, width, height, src);
                return Some((x, y));
            }
            if self.size < MAX_ATLAS_SIZE {
                self.grow();
            } else {
                return None;
            }
        }
    }

    fn try_place(&mut self, width: u32, height: u32) -> Option<(u32, u32)> {
        let padded_w = width + GLYPH_PADDING;
        let padded_h = height + GLYPH_PADDING;
        if padded_w + GLYPH_PADDING > self.size || padded_h + GLYPH_PADDING > self.size {
            return None;
        }
        if self.cursor_x + padded_w > self.size {
            self.cursor_x = GLYPH_PADDING;
            self.cursor_y = self.cursor_y.saturating_add(self.shelf_height);
            self.shelf_height = 0;
        }
        if self.cursor_y + padded_h > self.size {
            return None;
        }
        let x = self.cursor_x;
        let y = self.cursor_y;
        self.cursor_x += padded_w;
        self.shelf_height = self.shelf_height.max(padded_h);
        Some((x, y))
    }

    fn grow(&mut self) {
        let old_size = self.size;
        let new_size = (old_size * 2).min(MAX_ATLAS_SIZE);
        let bpp = self.bytes_per_pixel as usize;
        let mut new_pixels = vec![0u8; (new_size as usize) * (new_size as usize) * bpp];
        let old_stride = (old_size as usize) * bpp;
        let new_stride = (new_size as usize) * bpp;
        for row in 0..(old_size as usize) {
            let src_start = row * old_stride;
            let dst_start = row * new_stride;
            new_pixels[dst_start..dst_start + old_stride]
                .copy_from_slice(&self.pixels[src_start..src_start + old_stride]);
        }
        self.size = new_size;
        self.pixels = new_pixels;
        self.generation = self.generation.wrapping_add(1);
        self.dirty = true;
        self.dirty_y_min = 0;
        self.dirty_y_max = new_size;
    }

    fn blit(&mut self, x: u32, y: u32, width: u32, height: u32, src: &[u8]) {
        let bpp = self.bytes_per_pixel as usize;
        let dst_stride = (self.size as usize) * bpp;
        let src_stride = (width as usize) * bpp;
        for row in 0..(height as usize) {
            let dst_off = ((y as usize) + row) * dst_stride + (x as usize) * bpp;
            let src_off = row * src_stride;
            self.pixels[dst_off..dst_off + src_stride]
                .copy_from_slice(&src[src_off..src_off + src_stride]);
        }
        self.dirty = true;
        self.dirty_y_min = self.dirty_y_min.min(y);
        self.dirty_y_max = self.dirty_y_max.max(y + height);
    }
}

/// Rasterized bitmap input for inserting a glyph into [`GlyphAtlas`].
#[derive(Debug, Clone, Copy)]
pub struct GlyphBitmap<'a> {
    pub kind: AtlasKind,
    pub left: i32,
    pub top: i32,
    pub width: u32,
    pub height: u32,
    pub pixels: &'a [u8],
}

/// Dual-atlas glyph cache combining monochrome masks and RGBA color emoji.
pub struct GlyphAtlas {
    mask: TextureAtlas,
    color: TextureAtlas,
    entries: HashMap<GlyphKey, CachedGlyph>,
    /// Monotonically incremented whenever existing cached coordinates are invalidated
    /// (full `clear()` or eviction reset at `MAX_ATLAS_SIZE`, not pixel-preserving growth).
    clear_count: u64,
}

impl Default for GlyphAtlas {
    fn default() -> Self {
        Self::new()
    }
}

impl GlyphAtlas {
    pub fn new() -> Self {
        Self {
            mask: TextureAtlas::new(INITIAL_ATLAS_SIZE, 1),
            color: TextureAtlas::new(INITIAL_COLOR_ATLAS_SIZE, 4),
            entries: HashMap::with_capacity(512),
            clear_count: 0,
        }
    }

    /// Number of times this atlas has been cleared or evicted.
    #[inline]
    pub fn clear_count(&self) -> u64 {
        self.clear_count
    }

    #[inline]
    pub fn mask_atlas(&self) -> &TextureAtlas {
        &self.mask
    }

    #[inline]
    pub fn mask_atlas_mut(&mut self) -> &mut TextureAtlas {
        &mut self.mask
    }

    #[inline]
    pub fn color_atlas(&self) -> &TextureAtlas {
        &self.color
    }

    #[inline]
    pub fn color_atlas_mut(&mut self) -> &mut TextureAtlas {
        &mut self.color
    }

    #[inline]
    pub fn len(&self) -> usize {
        self.entries.len()
    }

    #[inline]
    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    #[inline]
    pub fn get(&self, key: &GlyphKey) -> Option<CachedGlyph> {
        self.entries.get(key).copied()
    }

    /// Clear all cached glyphs and reset both backing atlases (e.g. on font size change).
    pub fn clear(&mut self) {
        self.entries.clear();
        self.mask.reset();
        self.color.reset();
        self.clear_count = self.clear_count.wrapping_add(1);
    }

    /// Insert a rasterized glyph bitmap into the appropriate atlas.
    ///
    /// If the atlas hits `MAX_ATLAS_SIZE` and cannot fit the glyph, clears the cache
    /// and retries once so rendering never fails on long-running sessions.
    pub fn insert(&mut self, key: GlyphKey, bitmap: GlyphBitmap<'_>) -> CachedGlyph {
        if bitmap.width == 0 || bitmap.height == 0 {
            let empty = CachedGlyph::empty();
            self.entries.insert(key, empty);
            return empty;
        }

        let target = match bitmap.kind {
            AtlasKind::Mask => &mut self.mask,
            AtlasKind::Color => &mut self.color,
        };

        let placed = match target.allocate(bitmap.width, bitmap.height, bitmap.pixels) {
            Some(pos) => Some(pos),
            None => {
                // Atlas full at MAX_ATLAS_SIZE: evict and retry once.
                self.entries.retain(|_, v| v.kind != bitmap.kind);
                self.clear_count = self.clear_count.wrapping_add(1);
                let target = match bitmap.kind {
                    AtlasKind::Mask => &mut self.mask,
                    AtlasKind::Color => &mut self.color,
                };
                target.reset();
                target.allocate(bitmap.width, bitmap.height, bitmap.pixels)
            }
        };

        let cached = match placed {
            Some((atlas_x, atlas_y)) => CachedGlyph {
                kind: bitmap.kind,
                left: bitmap.left,
                top: bitmap.top,
                width: bitmap.width,
                height: bitmap.height,
                atlas_x,
                atlas_y,
            },
            None => CachedGlyph::empty(),
        };
        self.entries.insert(key, cached);
        cached
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn allocates_and_tracks_dirty_rows() {
        let mut atlas = TextureAtlas::new(64, 1);
        atlas.clear_dirty();
        assert!(!atlas.is_dirty());

        let data = vec![0xFFu8; 8 * 12];
        let (x, y) = atlas.allocate(8, 12, &data).expect("fits in 64x64");
        assert_eq!((x, y), (1, 1));
        assert_eq!(atlas.dirty_rows(), Some((1, 13)));
        assert_eq!(atlas.pixels()[(y * 64 + x) as usize], 0xFF);
    }

    #[test]
    fn grows_preserving_existing_pixels() {
        let mut atlas = TextureAtlas::new(64, 1);
        let a = vec![0xAAu8; 30 * 30];
        let (x0, y0) = atlas.allocate(30, 30, &a).unwrap();
        let b = vec![0xBBu8; 40 * 40];
        let (_x1, _y1) = atlas.allocate(40, 40, &b).unwrap();
        assert_eq!(atlas.size(), 128);
        assert_eq!(atlas.generation(), 2);
        // First glyph pixel must survive the copy during growth.
        assert_eq!(atlas.pixels()[(y0 * 128 + x0) as usize], 0xAA);
    }

    #[test]
    fn dual_atlas_separates_mask_and_color_glyphs() {
        let mut cache = GlyphAtlas::new();
        let k_mask = GlyphKey {
            engine_id: 0,
            font_idx: 0,
            glyph_id: 42,
            size_q: 112,
            synthetic_bold: false,
        };
        let k_color = GlyphKey {
            engine_id: 0,
            font_idx: 1,
            glyph_id: 99,
            size_q: 112,
            synthetic_bold: false,
        };
        let g_mask = cache.insert(
            k_mask,
            GlyphBitmap {
                kind: AtlasKind::Mask,
                left: 1,
                top: 10,
                width: 8,
                height: 12,
                pixels: &[200u8; 96],
            },
        );
        let g_color = cache.insert(
            k_color,
            GlyphBitmap {
                kind: AtlasKind::Color,
                left: 0,
                top: 16,
                width: 16,
                height: 16,
                pixels: &[255u8; 16 * 16 * 4],
            },
        );
        assert_eq!(g_mask.kind, AtlasKind::Mask);
        assert_eq!(g_color.kind, AtlasKind::Color);
        assert_eq!(cache.len(), 2);
        assert_eq!(cache.get(&k_mask), Some(g_mask));
        assert_eq!(cache.get(&k_color), Some(g_color));
    }
}
