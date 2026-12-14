//! Shared multi-pane rendering context ([`RenderContext`]).
//!
//! Owns one GPU device, queue, compiled pipelines, dual glyph atlas (CPU + GPU),
//! and font engine cache reused across all terminal panes in a process.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, Weak};

use crate::atlas::GlyphAtlas;
use crate::font::FontEngine;
use crate::gpu::GpuContext;

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct FontCacheKey {
    family: Option<String>,
    /// Logical point size in quarter-points (`round(pt * 4.0)`).
    size_q: u16,
    /// Display scale factor in hundredths (`round(scale * 100.0)`).
    scale_q: u16,
}

impl FontCacheKey {
    fn new(family: Option<&str>, font_size_pt: f32, scale_factor: f32) -> Self {
        let family = family.filter(|s| !s.is_empty()).map(str::to_owned);
        let pt = font_size_pt.clamp(6.0, 96.0);
        let scale = scale_factor.clamp(0.5, 4.0);
        Self {
            family,
            size_q: (pt * 4.0).round() as u16,
            scale_q: (scale * 100.0).round() as u16,
        }
    }
}

struct FontPool {
    entries: HashMap<FontCacheKey, Weak<Mutex<FontEngine>>>,
    /// Retains the most recently used engine so closing the last pane and opening
    /// a new one immediately reuses loaded fonts and glyph lookup caches.
    last_engine: Option<Arc<Mutex<FontEngine>>>,
    next_engine_id: u16,
}

impl FontPool {
    fn new() -> Self {
        Self {
            entries: HashMap::new(),
            last_engine: None,
            next_engine_id: 1,
        }
    }

    fn alloc_engine_id(&mut self) -> u16 {
        let id = self.next_engine_id;
        self.next_engine_id = self.next_engine_id.wrapping_add(1);
        if self.next_engine_id == 0 {
            self.next_engine_id = 1;
        }
        id
    }

    fn get_or_create(
        &mut self,
        family: Option<&str>,
        font_size_pt: f32,
        scale_factor: f32,
    ) -> Arc<Mutex<FontEngine>> {
        let key = FontCacheKey::new(family, font_size_pt, scale_factor);
        if let Some(weak) = self.entries.get(&key)
            && let Some(existing) = weak.upgrade()
        {
            self.last_engine = Some(Arc::clone(&existing));
            return existing;
        }

        // Prune dead weak entries before inserting a new engine.
        self.entries.retain(|_, w| w.strong_count() > 0);

        let engine_id = self.alloc_engine_id();
        let engine = Arc::new(Mutex::new(FontEngine::new_with_id(
            font_size_pt,
            scale_factor,
            key.family.as_deref(),
            engine_id,
        )));
        self.entries.insert(key, Arc::downgrade(&engine));
        self.last_engine = Some(Arc::clone(&engine));
        engine
    }

    fn live_count(&self) -> usize {
        self.entries
            .values()
            .filter(|w| w.strong_count() > 0)
            .count()
    }
}

/// Process-wide (or window-wide) shared rendering resources for multiple panes.
///
/// Shares one [`GpuContext`] (device, queue, shader pipelines, GPU atlas textures),
/// one CPU [`GlyphAtlas`], and a deduplicated [`FontEngine`] pool keyed by
/// `(font_family, font_size_pt, scale_factor)`.
///
/// Lock order invariant (deadlock-free): `FontEngine` -> `GlyphAtlas` -> `GpuContext::gpu_atlas`.
pub struct RenderContext {
    gpu: Option<Arc<GpuContext>>,
    atlas: Mutex<GlyphAtlas>,
    fonts: Mutex<FontPool>,
}

impl RenderContext {
    /// Create a shared rendering context (initializes GPU when an adapter is available,
    /// falling back to CPU-only headless mode otherwise).
    pub fn new() -> Arc<Self> {
        let mut atlas = GlyphAtlas::new();
        let gpu = GpuContext::new(&mut atlas).ok();
        Arc::new(Self {
            gpu,
            atlas: Mutex::new(atlas),
            fonts: Mutex::new(FontPool::new()),
        })
    }

    /// Create a shared rendering context with GPU timestamp queries enabled (benchmarks only).
    pub fn new_timed() -> Arc<Self> {
        let mut atlas = GlyphAtlas::new();
        let gpu = GpuContext::new_timed(&mut atlas).ok();
        Arc::new(Self {
            gpu,
            atlas: Mutex::new(atlas),
            fonts: Mutex::new(FontPool::new()),
        })
    }

    /// Whether a compatible GPU adapter was initialized for this context.
    #[inline]
    pub fn has_gpu(&self) -> bool {
        self.gpu.is_some()
    }

    /// Block until all submitted GPU work on the shared queue completes.
    pub fn wait_gpu_idle(&self) {
        if let Some(gpu) = &self.gpu {
            gpu.wait_idle();
        }
    }

    /// Total cached glyphs currently stored in the shared [`GlyphAtlas`].
    pub fn atlas_glyph_count(&self) -> usize {
        self.atlas.lock().unwrap_or_else(|e| e.into_inner()).len()
    }

    /// Number of live deduplicated [`FontEngine`] instances held in this context.
    pub fn cached_font_engines(&self) -> usize {
        self.fonts
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .live_count()
    }

    #[inline]
    pub(crate) fn gpu(&self) -> Option<&Arc<GpuContext>> {
        self.gpu.as_ref()
    }

    #[inline]
    pub(crate) fn atlas(&self) -> &Mutex<GlyphAtlas> {
        &self.atlas
    }

    pub(crate) fn font_engine(
        &self,
        family: Option<&str>,
        font_size_pt: f32,
        scale_factor: f32,
    ) -> Arc<Mutex<FontEngine>> {
        self.fonts
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get_or_create(family, font_size_pt, scale_factor)
    }
}
