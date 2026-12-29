//! High-level terminal rendering [`Surface`] tying together `nd7term::Terminal`,
//! `RenderState`, `SelectionGesture`, `FontEngine`, `GlyphAtlas`, `Scene`, and `GpuRenderer`.

use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use nd7term::clipboard::{ClipboardReadRequest, ClipboardWriteReply, ClipboardWriteRequest};
use nd7term::formatter::{Format, FormatterOptions, extras, format_terminal};
use nd7term::grid::{CellWide, ColorScheme, Effects, MouseEventMode};
use nd7term::input::focus::FocusEvent;
use nd7term::input::key::{KeyEncoderOptions, KeyEvent, OptionAsAlt};
use nd7term::input::mouse::{
    MouseAction, MouseButton, MouseEncoder, MouseEncoderSize, MouseEvent, MousePosition, mod_bits,
};
use nd7term::selection::{
    DEFAULT_GESTURE_BEHAVIORS, DEFAULT_WORD_BOUNDARIES, GestureDrag, GestureGeometry, GesturePress,
    GestureRelease, ScreenPoint, Selection, SelectionGesture,
};
use nd7term::size_report::Size as SizeReportSize;
use nd7term::{Config, Mode, RenderDirty, RenderState, Rgb, ScreenId, ScrollViewport, Terminal};

use crate::context::RenderContext;
use crate::cursor_anim::{CursorAnimConfig, CursorAnimContext, CursorAnimator};
use crate::font::{CellMetrics, FontEngine};
use crate::gpu::GpuRenderer;
use crate::scene::{
    CursorCell, CursorRenderMode, HighlightSpan, HoverUnderline, Scene, cursor_cell,
};

/// Default modern dark terminal colors (overridable by OSC 10/11/12).
const DEFAULT_BG: Rgb = Rgb::new(0x11, 0x13, 0x18);
const DEFAULT_FG: Rgb = Rgb::new(0xE6, 0xEA, 0xF2);
const DEFAULT_CURSOR: Rgb = Rgb::new(0x7A, 0xA2, 0xF7);

/// Default logical padding around the cell grid (multiplied by `scale_factor`).
pub(crate) const DEFAULT_PADDING_PT: f32 = 8.0;

/// Multi-click repeat window in nanoseconds (400 ms, standard macOS double-click interval).
const MULTI_CLICK_INTERVAL_NS: u64 = 400_000_000;

/// Configuration for creating a [`Surface`].
#[derive(Debug, Clone)]
pub struct SurfaceConfig {
    pub width_px: u32,
    pub height_px: u32,
    pub scale_factor: f32,
    pub font_size_pt: f32,
    pub font_family: Option<String>,
    pub scrollback_bytes: usize,
    pub option_as_alt: OptionAsAlt,
    /// Default terminal background opacity (`0.0` = transparent, `1.0` = opaque).
    pub background_opacity: f32,
}

impl Default for SurfaceConfig {
    fn default() -> Self {
        Self {
            width_px: 1280,
            height_px: 800,
            scale_factor: 2.0,
            font_size_pt: 13.0,
            font_family: None,
            scrollback_bytes: 10 * 1024 * 1024,
            option_as_alt: OptionAsAlt::False,
            background_opacity: 1.0,
        }
    }
}

#[inline]
fn clamp_opacity(opacity: f32) -> f32 {
    if opacity.is_finite() {
        opacity.clamp(0.0, 1.0)
    } else {
        1.0
    }
}

/// Grid dimensions and cell metrics reported back to the host window.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CellGridSize {
    pub cols: u16,
    pub rows: u16,
    pub cell_width_px: u32,
    pub cell_height_px: u32,
}

/// Telemetry captured on each rendered frame (used by Spike S2 benchmarks and HUDs).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct FrameStats {
    pub last_build_us: u64,
    pub last_gpu_us: u64,
    pub frames_rendered: u64,
    pub rects_drawn: u32,
    pub glyphs_drawn: u32,
    pub atlas_glyphs: u32,
}

/// Kind of Cmd-clickable link detected under a cursor cell.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LinkKind {
    Url = 1,
    FilePath = 2,
}

/// A URL or file path detected under a terminal cell.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DetectedLink {
    pub target: String,
    pub vp_row: u16,
    pub start_col: u16,
    pub end_col: u16,
    pub kind: LinkKind,
}

/// One scrollback/screen search match in absolute screen row coordinates.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct SearchMatch {
    abs_row: usize,
    start_col: u16,
    end_col: u16,
}

/// Summary returned by [`Surface::search_set_query`] and [`Surface::search_step`].
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct SearchStatus {
    /// Total number of matches across scrollback + active screen.
    pub total: u32,
    /// 1-based active match index (`0` when `total == 0`).
    pub current: u32,
}

/// Embedder callbacks invoked synchronously during `feed`, `resize`, or input calls.
pub trait SurfaceHost {
    /// Deliver encoded terminal input or VT query replies back to the PTY / socket.
    fn write_pty(&mut self, _bytes: &[u8]) {}
    /// Window title changed via OSC 0 / OSC 2.
    fn title_changed(&mut self, _title: &str) {}
    /// Working directory changed via OSC 7.
    fn pwd_changed(&mut self, _pwd: &str) {}
    /// Audible or visual bell (`BEL`).
    fn bell(&mut self) {}
    /// Desktop notification (OSC 9 / OSC 777).
    fn desktop_notification(&mut self, _title: &[u8], _body: &[u8]) {}
    /// Policy-gated clipboard write (OSC 52 / OSC 1337 / Kitty OSC 5522).
    /// Returns `true` if the host allowed and applied the write.
    fn clipboard_write(&mut self, _location: u8, _utf8: &[u8]) -> bool {
        false
    }
    /// Policy-gated clipboard read (OSC 52 `?`). Denied by default for security.
    fn clipboard_read(&mut self, _location: u8) -> bool {
        false
    }
    /// Synchronized output (DEC mode 2026) hold state changed.
    fn render_hold(&mut self, _held: bool) {}
    /// Progress report (OSC 9;4): `state` (0..=4), `progress` (-1 if none, else 0..=100).
    fn progress_report(&mut self, _state: u8, _progress: i16) {}
    /// Terminal requested a window resize (`CSI 8 ; rows ; cols t`).
    fn resize_request(&mut self, _rows: u16, _cols: u16) {}
}

/// No-op host implementation for tests and benchmarks.
pub struct NullHost;
impl SurfaceHost for NullHost {}

/// Safety upper bound for DEC mode 2026 (synchronized output) render holds so a
/// crashed or killed TUI that never emits `\x1b[?2026l` cannot freeze a pane forever.
const RENDER_HOLD_MAX_DURATION: Duration = Duration::from_millis(500);

/// Adapter bridging `nd7term::Effects` to [`SurfaceHost`] with safe policy defaults.
struct HostEffects<'a> {
    host: &'a mut dyn SurfaceHost,
    size: SizeReportSize,
    render_held: &'a mut bool,
    render_held_since: &'a mut Option<Instant>,
}

impl Effects for HostEffects<'_> {
    fn write_pty(&mut self, bytes: &[u8]) {
        self.host.write_pty(bytes);
    }

    fn has_write_pty(&self) -> bool {
        true
    }

    fn xtversion(&mut self) -> Option<String> {
        Some(format!("nd7-render {}", crate::VERSION))
    }

    fn device_attributes(&mut self) -> Option<nd7term::grid::DeviceAttributes> {
        Some(nd7term::grid::DeviceAttributes {
            primary_features: vec![22, 52],
            ..nd7term::grid::DeviceAttributes::default()
        })
    }

    fn color_scheme(&mut self) -> Option<ColorScheme> {
        Some(ColorScheme::Dark)
    }

    fn size(&mut self) -> Option<SizeReportSize> {
        Some(self.size)
    }

    fn bell(&mut self) {
        self.host.bell();
    }

    fn render_hold(&mut self, held: bool) {
        *self.render_held = held;
        *self.render_held_since = if held {
            Some(self.render_held_since.unwrap_or_else(Instant::now))
        } else {
            None
        };
        self.host.render_hold(held);
    }

    fn resize_window(&mut self, req: nd7term::action::ResizeWindow) {
        self.host.resize_request(req.rows, req.columns);
    }

    fn title_changed(&mut self, title: &str) {
        self.host.title_changed(title);
    }

    fn pwd_changed(&mut self, pwd: &str) {
        self.host.pwd_changed(pwd);
    }

    fn desktop_notification(&mut self, title: &[u8], body: &[u8]) {
        self.host.desktop_notification(title, body);
    }

    fn progress_report(&mut self, state: nd7term::osc::ProgressState, progress: Option<u8>) {
        let p = progress.map_or(-1i16, i16::from);
        self.host.progress_report(state as u8, p);
    }

    fn has_clipboard_read(&self) -> bool {
        // OSC 52 clipboard reads remain denied by default (security policy).
        false
    }

    fn has_clipboard_write(&self) -> bool {
        true
    }

    fn clipboard_write(&mut self, req: &ClipboardWriteRequest<'_>) -> Option<ClipboardWriteReply> {
        let mut allowed = false;
        for item in req.contents {
            if item.mime.is_empty() || item.mime == b"text/plain" {
                allowed = self.host.clipboard_write(req.location as u8, item.data);
                break;
            }
        }
        if allowed {
            Some(ClipboardWriteReply::Success { remember: false })
        } else {
            Some(ClipboardWriteReply::Denied)
        }
    }

    fn clipboard_read(
        &mut self,
        req: &ClipboardReadRequest<'_>,
    ) -> Option<nd7term::clipboard::ClipboardReadReply> {
        let _ = self.host.clipboard_read(req.location as u8);
        Some(nd7term::clipboard::ClipboardReadReply::Denied)
    }
}

/// Complete terminal surface owning VT state, scene, and per-pane GPU target while
/// sharing GPU device, queue, pipelines, glyph atlas, and font cache via [`RenderContext`].
pub struct Surface {
    context: Arc<RenderContext>,
    fonts: Arc<Mutex<FontEngine>>,
    font_family: Option<String>,
    font_size_pt: f32,
    metrics: CellMetrics,
    terminal: Terminal,
    render_state: RenderState,
    scene: Scene,
    cursor_animator: CursorAnimator,
    gpu: Option<GpuRenderer>,
    host: Box<dyn SurfaceHost>,
    mouse_encoder: MouseEncoder,
    selection_gesture: SelectionGesture,
    width_px: u32,
    height_px: u32,
    scale_factor: f32,
    padding_px: (f32, f32),
    focused: bool,
    background_opacity: f32,
    render_held: bool,
    render_held_since: Option<Instant>,
    force_redraw: bool,
    option_as_alt: OptionAsAlt,
    origin_instant: Instant,
    left_button_down: bool,
    left_mouse_in_pty: bool,
    scene_viewport_offset: Option<usize>,
    stats: FrameStats,
    search_query: String,
    search_case_sensitive: bool,
    search_matches: Vec<SearchMatch>,
    search_active_index: Option<usize>,
    hover_link: Option<HoverUnderline>,
}

impl Surface {
    /// Create a surface bound to a macOS `CAMetalLayer` with a private [`RenderContext`].
    ///
    /// # Safety
    /// `layer` must be a valid, non-null `CAMetalLayer*` that outlives this [`Surface`].
    #[cfg(target_os = "macos")]
    pub unsafe fn new_metal(
        layer: *mut core::ffi::c_void,
        config: SurfaceConfig,
        host: Box<dyn SurfaceHost>,
    ) -> Result<Self, String> {
        let context = RenderContext::new();
        // SAFETY: Forwarded from caller's `CAMetalLayer*` invariant.
        unsafe { Self::new_metal_shared(context, layer, config, host) }
    }

    /// Create a surface bound to a macOS `CAMetalLayer` sharing `context`'s GPU device,
    /// queue, pipelines, glyph atlas, and font cache.
    ///
    /// # Safety
    /// `layer` must be a valid, non-null `CAMetalLayer*` that outlives this [`Surface`].
    #[cfg(target_os = "macos")]
    pub unsafe fn new_metal_shared(
        context: Arc<RenderContext>,
        layer: *mut core::ffi::c_void,
        config: SurfaceConfig,
        host: Box<dyn SurfaceHost>,
    ) -> Result<Self, String> {
        let gpu_ctx = context
            .gpu()
            .cloned()
            .ok_or_else(|| "no compatible Metal GPU adapter found".to_owned())?;
        // SAFETY: Caller guarantees `layer` is a live `CAMetalLayer*` for the surface's lifetime.
        let gpu = unsafe {
            GpuRenderer::new_metal_layer_shared(gpu_ctx, layer, config.width_px, config.height_px)?
        };
        Ok(Self::from_parts(context, config, Some(gpu), host))
    }

    /// Create a headless surface with a private [`RenderContext`] (attempts offscreen GPU,
    /// falls back to CPU-only if no adapter).
    pub fn new_headless(config: SurfaceConfig, host: Box<dyn SurfaceHost>) -> Self {
        let context = RenderContext::new();
        Self::new_headless_shared(context, config, host)
    }

    /// Create a headless surface sharing `context`'s GPU device, queue, pipelines,
    /// glyph atlas, and font cache.
    pub fn new_headless_shared(
        context: Arc<RenderContext>,
        config: SurfaceConfig,
        host: Box<dyn SurfaceHost>,
    ) -> Self {
        let gpu = context.gpu().map(|g| {
            GpuRenderer::new_offscreen_shared(Arc::clone(g), config.width_px, config.height_px)
        });
        Self::from_parts(context, config, gpu, host)
    }

    /// Headless surface whose renderer times each frame on the GPU, readable
    /// through [`Surface::last_gpu_timestamp_us`].
    ///
    /// For benchmarks: it needs a `TIMESTAMP_QUERY` adapter and adds a query
    /// resolve and a buffer copy to every frame. Everything it draws, and the
    /// order it draws it in, is unchanged.
    pub fn new_headless_timed(config: SurfaceConfig, host: Box<dyn SurfaceHost>) -> Self {
        let context = RenderContext::new_timed();
        Self::new_headless_timed_shared(context, config, host)
    }

    /// Create a timestamp-queried headless surface sharing `context` (must come from
    /// [`RenderContext::new_timed`]).
    pub fn new_headless_timed_shared(
        context: Arc<RenderContext>,
        config: SurfaceConfig,
        host: Box<dyn SurfaceHost>,
    ) -> Self {
        let gpu = context.gpu().and_then(|g| {
            GpuRenderer::new_offscreen_timed_shared(
                Arc::clone(g),
                config.width_px,
                config.height_px,
            )
            .ok()
        });
        Self::from_parts(context, config, gpu, host)
    }

    fn from_parts(
        context: Arc<RenderContext>,
        config: SurfaceConfig,
        gpu: Option<GpuRenderer>,
        host: Box<dyn SurfaceHost>,
    ) -> Self {
        let scale = config.scale_factor.clamp(0.5, 4.0);
        let font_size_pt = config.font_size_pt.clamp(6.0, 96.0);
        let font_family = config.font_family.filter(|s| !s.is_empty());
        let fonts = context.font_engine(font_family.as_deref(), font_size_pt, scale);
        let metrics = fonts.lock().unwrap_or_else(|e| e.into_inner()).metrics();
        let pad = (DEFAULT_PADDING_PT * scale).round();
        let padding_px = (pad, pad);
        let grid = compute_grid_size(config.width_px, config.height_px, padding_px, metrics);

        let mut term = Terminal::new(Config::new(grid.cols, grid.rows));
        // DEC mode 2027 stores a whole grapheme cluster in one cell. Without it an
        // emoji sequence is split over one cell per codepoint. Set it as the reset
        // default, not just the current value, so a full reset (RIS, `\x1bc`) leaves
        // it on: `Terminal::full_reset` restores mode values from their defaults.
        term.set_mode_default(Mode::GraphemeCluster, true);
        term.set_scrollback_max_bytes(Some(config.scrollback_bytes));
        term.set_default_background(Some(DEFAULT_BG));
        term.set_default_foreground(Some(DEFAULT_FG));
        term.set_default_cursor(Some(DEFAULT_CURSOR));
        // Clear initial colors_dirty flag so RenderState's first uninitialized
        // capture does not leave colors_dirty set for a redundant second frame.
        let _ = term.take_colors_dirty();
        let _ = term.resize(
            grid.cols,
            grid.rows,
            Some((grid.cell_width_px, grid.cell_height_px)),
        );

        let background_opacity = clamp_opacity(config.background_opacity);
        let mut scene = Scene::new();
        scene.set_background_opacity(background_opacity);

        let mut mouse_encoder = MouseEncoder::new();
        mouse_encoder.set_track_last_cell(true);
        let mut surface = Self {
            context,
            fonts,
            font_family,
            font_size_pt,
            metrics,
            terminal: term,
            render_state: RenderState::new(),
            scene,
            cursor_animator: CursorAnimator::default(),
            gpu,
            host,
            mouse_encoder,
            selection_gesture: SelectionGesture::new(),
            width_px: config.width_px.max(1),
            height_px: config.height_px.max(1),
            scale_factor: scale,
            padding_px,
            focused: true,
            background_opacity,
            render_held: false,
            render_held_since: None,
            force_redraw: true,
            option_as_alt: config.option_as_alt,
            origin_instant: Instant::now(),
            left_button_down: false,
            left_mouse_in_pty: false,
            scene_viewport_offset: None,
            stats: FrameStats::default(),
            search_query: String::new(),
            search_case_sensitive: false,
            search_matches: Vec::new(),
            search_active_index: None,
            hover_link: None,
        };
        surface.sync_mouse_encoder_geometry();
        surface
    }

    /// Return current grid dimensions and physical cell pixel size.
    pub fn cell_grid_size(&self) -> CellGridSize {
        let m = self.metrics;
        CellGridSize {
            cols: self.terminal.cols(),
            rows: self.terminal.rows(),
            cell_width_px: m.width_px.round().max(1.0) as u32,
            cell_height_px: m.height_px.round().max(1.0) as u32,
        }
    }

    /// Return where the cursor was drawn in the last rendered frame, with its DECTCEM
    /// visibility, or `None` if the cursor is outside the viewport or nothing has rendered yet.
    ///
    /// The position holds whether or not the cursor is visible.
    pub fn cursor_rect(&self) -> Option<(CursorCell, bool)> {
        let cell = cursor_cell(&self.render_state, self.metrics, self.padding_px)?;
        Some((cell, self.render_state.cursor().visible))
    }

    /// Return current default background opacity in `0.0..=1.0`.
    #[inline]
    pub fn background_opacity(&self) -> f32 {
        self.background_opacity
    }

    /// Update default terminal background opacity (`0.0` = transparent, `1.0` = opaque;
    /// non-finite values default to `1.0`). Explicit SGR cell backgrounds, cursor,
    /// selection, and foreground glyphs remain crisp and opaque.
    pub fn set_background_opacity(&mut self, opacity: f32) {
        let clamped = clamp_opacity(opacity);
        if (clamped - self.background_opacity).abs() > f32::EPSILON {
            self.background_opacity = clamped;
            self.scene.set_background_opacity(clamped);
            self.force_redraw = true;
        }
    }

    /// Return latest frame timing and primitive statistics.
    pub fn stats(&self) -> FrameStats {
        self.stats
    }

    /// Access the underlying `nd7term::Terminal` (read-only).
    pub fn terminal(&self) -> &Terminal {
        &self.terminal
    }

    /// Physical-pixel padding between the surface edge and the top-left cell.
    pub fn padding_px(&self) -> (f32, f32) {
        self.padding_px
    }

    /// Read back the last rendered frame of a headless surface as `(width, height, BGRA8)`.
    ///
    /// Returns `None` when the surface draws to a window layer or has no GPU adapter.
    pub fn readback(&self) -> Option<(u32, u32, Vec<u8>)> {
        self.gpu.as_ref()?.readback_offscreen()
    }

    /// Paths and byte sizes of the font files in use, for test fingerprints.
    pub fn font_files(&self) -> Vec<(std::path::PathBuf, u64)> {
        self.fonts
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .active_font_files()
    }

    /// Wait for submitted GPU work (useful in offscreen benchmarks).
    pub fn wait_gpu_idle(&self) {
        if let Some(gpu) = &self.gpu {
            gpu.wait_idle();
        }
    }

    /// GPU time of the last frame in microseconds, from the renderer's
    /// timestamp queries. `None` unless the surface came from
    /// [`Surface::new_headless_timed`]. Call it after [`Surface::wait_gpu_idle`].
    pub fn last_gpu_timestamp_us(&self) -> Option<f64> {
        self.gpu.as_ref()?.last_gpu_us()
    }

    /// Feed raw PTY / socket bytes into `libnd7term`, dispatching policy callbacks.
    pub fn feed(&mut self, bytes: &[u8]) {
        if bytes.is_empty() {
            return;
        }
        let size = self.size_report_size();
        let mut effects = HostEffects {
            host: self.host.as_mut(),
            size,
            render_held: &mut self.render_held,
            render_held_since: &mut self.render_held_since,
        };
        self.terminal.feed_with_effects(bytes, &mut effects);
    }

    /// Resize the surface in physical pixels and reflow the terminal grid.
    pub fn resize(&mut self, width_px: u32, height_px: u32, scale_factor: f32) -> CellGridSize {
        let w = width_px.max(1);
        let h = height_px.max(1);
        let scale = scale_factor.clamp(0.5, 4.0);
        if (scale - self.scale_factor).abs() > f32::EPSILON {
            self.scale_factor = scale;
            self.fonts =
                self.context
                    .font_engine(self.font_family.as_deref(), self.font_size_pt, scale);
            self.metrics = self
                .fonts
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .metrics();
            let pad = (DEFAULT_PADDING_PT * scale).round();
            self.padding_px = (pad, pad);
        }
        self.width_px = w;
        self.height_px = h;
        if let Some(gpu) = &mut self.gpu {
            gpu.resize(w, h);
        }
        self.apply_grid_resize()
    }

    /// Update font size in logical points, resizing the grid without disturbing other panes
    /// sharing the same [`RenderContext`].
    pub fn set_font_size(&mut self, font_size_pt: f32) -> CellGridSize {
        let pt = font_size_pt.clamp(6.0, 96.0);
        self.font_size_pt = pt;
        self.fonts = self
            .context
            .font_engine(self.font_family.as_deref(), pt, self.scale_factor);
        self.metrics = self
            .fonts
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .metrics();
        self.apply_grid_resize()
    }

    /// Update the primary font family (`None` or empty string restores default monospace),
    /// resizing the grid to match the new font's cell metrics.
    pub fn set_font_family(&mut self, font_family: Option<&str>) -> CellGridSize {
        let next = font_family
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned);
        if self.font_family == next {
            return self.cell_grid_size();
        }
        self.font_family = next;
        self.fonts = self.context.font_engine(
            self.font_family.as_deref(),
            self.font_size_pt,
            self.scale_factor,
        );
        self.metrics = self
            .fonts
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .metrics();
        self.apply_grid_resize()
    }

    /// Enable or disable OpenType programming font ligatures (`calt`/`liga`) on
    /// ASCII operator runs.
    pub fn set_ligatures(&mut self, enabled: bool) {
        if self.scene.set_ligatures(enabled) {
            self.force_redraw = true;
        }
    }

    /// Configure smooth GPU cursor movement animation.
    pub fn set_cursor_animation(&mut self, config: CursorAnimConfig) {
        if self.cursor_animator.set_config(config) {
            if !self.cursor_animator.is_enabled() {
                self.scene.cursor_quads.clear();
            }
            self.force_redraw = true;
        }
    }

    /// Return the active smooth cursor animation configuration.
    #[inline]
    pub fn cursor_animation(&self) -> CursorAnimConfig {
        self.cursor_animator.config()
    }

    /// Returns `true` while a smooth cursor animation is in flight and needs
    /// further display-link frames until it settles.
    #[inline]
    pub fn is_cursor_animating(&self) -> bool {
        self.cursor_animator.is_animating()
    }

    fn cursor_anim_context(&self) -> CursorAnimContext {
        CursorAnimContext {
            screen: self.terminal.active_screen(),
            scroll_above_bottom: self.scroll_lines_above_bottom(),
            focused: self.focused,
            cell_width_px: self.metrics.width_px,
            cell_height_px: self.metrics.height_px,
            padding_px: self.padding_px,
            stroke_px: self.metrics.scale_factor.max(1.0).round(),
        }
    }

    fn apply_grid_resize(&mut self) -> CellGridSize {
        let grid = compute_grid_size(self.width_px, self.height_px, self.padding_px, self.metrics);
        let size = SizeReportSize {
            rows: grid.rows,
            columns: grid.cols,
            cell_width: grid.cell_width_px,
            cell_height: grid.cell_height_px,
        };
        let mut effects = HostEffects {
            host: self.host.as_mut(),
            size,
            render_held: &mut self.render_held,
            render_held_since: &mut self.render_held_since,
        };
        let _ = self.terminal.resize_with_effects(
            grid.cols,
            grid.rows,
            Some((grid.cell_width_px, grid.cell_height_px)),
            &mut effects,
        );
        self.sync_mouse_encoder_geometry();
        self.cursor_animator.reset_snap();
        self.force_redraw = true;
        grid
    }

    /// Render a frame if dirty (or if `force` is true, or if a smooth cursor
    /// animation is in flight). Returns `true` if a frame was rendered.
    pub fn render(&mut self, force: bool) -> Result<bool, String> {
        if self.render_held {
            let timed_out = self
                .render_held_since
                .is_some_and(|t0| t0.elapsed() >= RENDER_HOLD_MAX_DURATION);
            if timed_out {
                self.render_held = false;
                self.render_held_since = None;
                // Also clear `Mode::SynchronizedOutput` inside `libnd7term` so
                // future `\x1b[?2026h` sequences are not suppressed as redundant.
                self.terminal.set_mode(Mode::SynchronizedOutput, false);
                self.force_redraw = true;
            } else if !force {
                return Ok(false);
            }
        }
        self.render_state.update(&mut self.terminal);
        let grid_dirty =
            self.render_state.dirty() != RenderDirty::False || self.force_redraw || force;
        let anim_enabled = self.cursor_animator.is_enabled();

        if !grid_dirty && (!anim_enabled || !self.cursor_animator.is_animating()) {
            return Ok(false);
        }

        let t0 = Instant::now();
        let atlas_glyphs = if anim_enabled && !grid_dirty {
            // Animation-only fast path: advance the cursor spring without rebuilding
            // terminal rows unless block-cursor glyph inversion just flipped.
            let prev_covered = self.cursor_animator.target_cell_covered();
            let advanced = self.cursor_animator.advance(t0);
            if !advanced && !self.cursor_animator.is_animating() {
                return Ok(false);
            }
            let now_covered = self.cursor_animator.target_cell_covered();
            self.cursor_animator
                .emit_quads(&mut self.scene.cursor_quads);

            let mut atlas = self
                .context
                .atlas()
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            if prev_covered != now_covered || self.scene.is_atlas_stale(&atlas) {
                // Respect the strict `FontEngine -> GlyphAtlas` lock order
                // documented in `context.rs` by releasing `atlas` before locking `fonts`.
                drop(atlas);
                let mut fonts = self.fonts.lock().unwrap_or_else(|e| e.into_inner());
                atlas = self
                    .context
                    .atlas()
                    .lock()
                    .unwrap_or_else(|e| e.into_inner());
                fonts.sync_atlas(&atlas);
                let _ = self.scene.build_with_cursor_mode(
                    &self.render_state,
                    &mut fonts,
                    &mut atlas,
                    self.focused,
                    self.padding_px,
                    CursorRenderMode::External {
                        invert_block_cursor: now_covered,
                    },
                );
                self.scene_viewport_offset = Some(self.terminal.viewport_row_offset());
                let highlights = self.visible_search_highlights();
                self.scene.apply_overlays(
                    &highlights,
                    self.hover_link,
                    self.metrics,
                    self.padding_px,
                );
                drop(fonts);
            }
            let t1 = Instant::now();
            self.stats.last_build_us = (t1 - t0).as_micros() as u64;

            if let Some(gpu) = &mut self.gpu {
                gpu.render(&self.scene, &mut atlas)?;
            }
            let t2 = Instant::now();
            self.stats.last_gpu_us = (t2 - t1).as_micros() as u64;
            atlas.len() as u32
        } else {
            let anim_ctx = anim_enabled.then(|| self.cursor_anim_context());
            let mut fonts = self.fonts.lock().unwrap_or_else(|e| e.into_inner());
            let mut atlas = self
                .context
                .atlas()
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            fonts.sync_atlas(&atlas);

            if let Some(ctx) = anim_ctx {
                let initial_invert = self.cursor_animator.target_cell_covered();
                let target = self.scene.build_with_cursor_mode(
                    &self.render_state,
                    &mut fonts,
                    &mut atlas,
                    self.focused,
                    self.padding_px,
                    CursorRenderMode::External {
                        invert_block_cursor: initial_invert,
                    },
                );
                self.cursor_animator.sync_target(target, ctx, t0);
                let now_invert = self.cursor_animator.target_cell_covered();
                if now_invert != initial_invert {
                    // Only the 1 cursor row changes its `block_cursor_col` cache key.
                    let _ = self.scene.build_with_cursor_mode(
                        &self.render_state,
                        &mut fonts,
                        &mut atlas,
                        self.focused,
                        self.padding_px,
                        CursorRenderMode::External {
                            invert_block_cursor: now_invert,
                        },
                    );
                }
                self.cursor_animator
                    .emit_quads(&mut self.scene.cursor_quads);
            } else {
                self.scene.build(
                    &self.render_state,
                    &mut fonts,
                    &mut atlas,
                    self.focused,
                    self.padding_px,
                );
            }
            self.scene_viewport_offset = Some(self.terminal.viewport_row_offset());

            let highlights = self.visible_search_highlights();
            self.scene
                .apply_overlays(&highlights, self.hover_link, self.metrics, self.padding_px);
            drop(fonts);
            let t1 = Instant::now();
            self.stats.last_build_us = (t1 - t0).as_micros() as u64;

            if let Some(gpu) = &mut self.gpu {
                gpu.render(&self.scene, &mut atlas)?;
            }
            let t2 = Instant::now();
            self.stats.last_gpu_us = (t2 - t1).as_micros() as u64;
            atlas.len() as u32
        };

        self.render_state.clean();
        self.force_redraw = false;

        self.stats.frames_rendered += 1;
        self.stats.rects_drawn = (self.scene.rects.len() + self.scene.cursor_quads.len()) as u32;
        self.stats.glyphs_drawn = self.scene.glyphs.len() as u32;
        self.stats.atlas_glyphs = atlas_glyphs;
        Ok(true)
    }

    /// Encode a key event via `libnd7term` and forward any bytes to `host.write_pty`.
    /// Returns `true` if bytes were produced.
    pub fn handle_key(&mut self, event: &KeyEvent<'_>) -> bool {
        let mut opts = KeyEncoderOptions::from_terminal(&self.terminal);
        opts.macos_option_as_alt = self.option_as_alt;
        let mut out = Vec::with_capacity(16);
        nd7term::input::key::encode_into(event, &opts, &mut out);
        if out.is_empty() {
            return false;
        }
        // Typing snaps viewport back to bottom if scrolled up.
        if !self.terminal.viewport_active() {
            self.terminal.scroll_viewport(ScrollViewport::Bottom);
            self.force_redraw = true;
        }
        self.host.write_pty(&out);
        true
    }

    /// Encode pasted UTF-8 bytes honoring bracketed paste mode and send to `host.write_pty`.
    pub fn handle_paste(&mut self, bytes: &[u8]) -> bool {
        if bytes.is_empty() {
            return false;
        }
        let encoded = self.terminal.encode_paste(bytes);
        if encoded.is_empty() {
            return false;
        }
        if !self.terminal.viewport_active() {
            self.terminal.scroll_viewport(ScrollViewport::Bottom);
            self.force_redraw = true;
        }
        self.host.write_pty(&encoded);
        true
    }

    /// Update window focus state and emit focus reporting (`CSI I` / `CSI O`) if enabled.
    pub fn handle_focus(&mut self, focused: bool) {
        if self.focused != focused {
            self.focused = focused;
            self.force_redraw = true;
        }
        if !focused {
            self.left_button_down = false;
            self.left_mouse_in_pty = false;
        }
        let ev = if focused {
            FocusEvent::Gained
        } else {
            FocusEvent::Lost
        };
        let bytes = self.terminal.encode_focus(ev);
        if !bytes.is_empty() {
            self.host.write_pty(bytes);
        }
    }

    /// Handle a pointer event in physical surface pixels.
    ///
    /// Routes to terminal mouse reporting when active (unless Shift bypasses it),
    /// otherwise drives `nd7term::SelectionGesture` for click/double-click/triple-click/drag.
    pub fn handle_mouse(&mut self, event: MouseEvent) -> bool {
        let shift_held = (event.mods & mod_bits::SHIFT) != 0;
        let mouse_mode = self.terminal.mouse_event_mode();
        let is_left = event.button == Some(MouseButton::Left);

        // Latch left-button gesture routing at Press time so releasing or
        // pressing Shift mid-drag never splits a single gesture between local
        // selection and PTY mouse tracking.
        let route_to_pty = if is_left {
            match event.action {
                MouseAction::Press => {
                    let to_pty = mouse_mode != MouseEventMode::None && !shift_held;
                    self.left_mouse_in_pty = to_pty;
                    if to_pty {
                        self.left_button_down = false;
                    }
                    to_pty
                }
                MouseAction::Motion => {
                    if self.left_button_down {
                        false
                    } else if self.left_mouse_in_pty {
                        mouse_mode != MouseEventMode::None
                    } else {
                        mouse_mode != MouseEventMode::None && !shift_held
                    }
                }
                MouseAction::Release => {
                    if self.left_button_down {
                        false
                    } else {
                        let was_in_pty = self.left_mouse_in_pty;
                        self.left_mouse_in_pty = false;
                        was_in_pty && mouse_mode != MouseEventMode::None
                    }
                }
            }
        } else {
            mouse_mode != MouseEventMode::None && !shift_held && !self.left_button_down
        };

        if route_to_pty {
            self.mouse_encoder.set_from_terminal(&self.terminal);
            match event.action {
                MouseAction::Press => self.mouse_encoder.set_any_button_pressed(true),
                MouseAction::Release => self.mouse_encoder.set_any_button_pressed(false),
                MouseAction::Motion => {}
            }
            let mut out = Vec::with_capacity(32);
            self.mouse_encoder.encode_into(&event, &mut out);
            if !out.is_empty() {
                self.host.write_pty(&out);
                return true;
            }
            return false;
        }

        // Local selection gesture handling (Left button press / drag / release).
        if event.action == MouseAction::Motion && self.left_button_down {
            let _ = self.update_selection_drag(event.pos, event.mods);
            return true;
        }
        let Some((pin, logical_xpos)) = self.pixel_to_screen_point(event.pos) else {
            if is_left && event.action == MouseAction::Release {
                self.left_button_down = false;
            }
            return false;
        };
        match event.action {
            MouseAction::Press if is_left => {
                self.left_button_down = true;
                self.left_mouse_in_pty = false;
                let now_ns = self.origin_instant.elapsed().as_nanos() as i128;
                let sel = self.selection_gesture.press(
                    &mut self.terminal,
                    GesturePress {
                        time_ns: Some(now_ns),
                        pin,
                        xpos: logical_xpos,
                        ypos: f64::from(event.pos.y),
                        max_distance: f64::from(self.metrics.width_px),
                        repeat_interval_ns: MULTI_CLICK_INTERVAL_NS,
                        word_boundary_codepoints: DEFAULT_WORD_BOUNDARIES,
                        behaviors: DEFAULT_GESTURE_BEHAVIORS,
                    },
                );
                if let Some(s) = sel {
                    self.terminal.set_selection(s);
                } else {
                    self.terminal.clear_selection();
                }
                self.force_redraw = true;
                true
            }
            MouseAction::Release if is_left && self.left_button_down => {
                self.left_button_down = false;
                self.selection_gesture
                    .release(&self.terminal, GestureRelease { pin: Some(pin) });
                true
            }
            _ => false,
        }
    }

    /// Scroll the terminal viewport (positive = down/newer, negative = up/scrollback),
    /// or send mouse wheel / arrow sequences when mouse tracking or alternate scroll is active.
    ///
    /// While a local left-button selection gesture is active (`left_button_down`),
    /// bypasses PTY mouse/arrow forwarding, scrolls primary scrollback, and
    /// extends the active selection to the cell now under `pos`.
    pub fn handle_scroll(&mut self, delta_lines: i32, mods: u16, pos: MousePosition) -> bool {
        if delta_lines == 0 {
            return false;
        }
        let selecting = self.left_button_down;
        if !selecting {
            let mouse_mode = self.terminal.mouse_event_mode();
            if mouse_mode != MouseEventMode::None {
                self.mouse_encoder.set_from_terminal(&self.terminal);
                let btn = if delta_lines < 0 {
                    MouseButton::Four
                } else {
                    MouseButton::Five
                };
                let steps = delta_lines.unsigned_abs().min(10);
                let mut out = Vec::new();
                for _ in 0..steps {
                    self.mouse_encoder.encode_into(
                        &MouseEvent {
                            action: MouseAction::Press,
                            button: Some(btn),
                            mods,
                            pos,
                        },
                        &mut out,
                    );
                }
                if !out.is_empty() {
                    self.host.write_pty(&out);
                    return true;
                }
            }

            // In alternate screen, map scroll wheel to up/down arrows for pagers (less, man, etc.).
            if self.terminal.active_screen() == ScreenId::Alternate {
                let seq: &[u8] = if self.terminal.get_mode(Mode::CursorKeys) {
                    if delta_lines < 0 {
                        b"\x1bOA"
                    } else {
                        b"\x1bOB"
                    }
                } else if delta_lines < 0 {
                    b"\x1b[A"
                } else {
                    b"\x1b[B"
                };
                let steps = delta_lines.unsigned_abs().min(10);
                let mut out = Vec::with_capacity(seq.len() * steps as usize);
                for _ in 0..steps {
                    out.extend_from_slice(seq);
                }
                self.host.write_pty(&out);
                return true;
            }
        } else if self.terminal.active_screen() == ScreenId::Alternate {
            // Alternate screen has no scrollback; never leak arrows or mouse
            // wheel sequences into a TUI while a local selection drag is active.
            return false;
        }

        let prev_offset = self.terminal.viewport_row_offset();
        self.terminal.scroll_viewport(ScrollViewport::Delta(
            isize::try_from(delta_lines).unwrap_or(0),
        ));
        let new_offset = self.terminal.viewport_row_offset();
        if new_offset == prev_offset {
            return false;
        }
        if selecting {
            let _ = self.update_selection_drag(pos, mods);
        }
        self.cursor_animator.reset_snap();
        self.force_redraw = true;
        true
    }

    /// Extend the active local selection gesture to physical pixel position `pos`.
    fn update_selection_drag(&mut self, pos: MousePosition, mods: u16) -> bool {
        let Some((pin, logical_xpos)) = self.pixel_to_screen_point(pos) else {
            return false;
        };
        let geom = self.gesture_geometry();
        let rect_mode = (mods & mod_bits::ALT) != 0;
        if let Some(s) = self.selection_gesture.drag(
            &self.terminal,
            GestureDrag {
                pin,
                xpos: logical_xpos,
                ypos: f64::from(pos.y),
                rectangle: rect_mode,
                word_boundary_codepoints: DEFAULT_WORD_BOUNDARIES,
                geometry: geom,
            },
        ) {
            self.terminal.set_selection(s);
            self.force_redraw = true;
            true
        } else {
            false
        }
    }

    /// Extract currently selected text as UTF-8, or `None` if no selection is active.
    pub fn selection_text(&self) -> Option<String> {
        let sel = self.terminal.selection()?;
        let opts = FormatterOptions {
            emit: Format::Plain,
            unwrap: true,
            trim: false,
            selection: Some(sel),
            extras: extras::NONE,
            ..FormatterOptions::default()
        };
        let bytes = format_terminal(&self.terminal, &opts);
        Some(
            String::from_utf8(bytes)
                .unwrap_or_else(|e| String::from_utf8_lossy(e.as_bytes()).into()),
        )
    }

    /// Clear any active text selection.
    pub fn clear_selection(&mut self) {
        self.terminal.clear_selection();
        self.selection_gesture.reset(&mut self.terminal);
        self.force_redraw = true;
    }

    /// Select all visible and scrollback content on the active screen.
    pub fn select_all(&mut self) {
        let total = self.terminal.total_rows();
        let cols = self.terminal.cols();
        if total == 0 || cols == 0 {
            return;
        }
        let sel = Selection::new(
            ScreenPoint::new(0, 0),
            ScreenPoint::new(total - 1, cols - 1),
            false,
        );
        if self.terminal.set_selection(sel) {
            self.force_redraw = true;
        }
    }

    /// Number of lines scrolled above the bottom of the primary screen (`0` when
    /// pinned at the bottom or on the alternate screen).
    pub fn scroll_lines_above_bottom(&self) -> usize {
        if self.terminal.active_screen() == ScreenId::Alternate {
            return 0;
        }
        let total = self.terminal.total_rows();
        let rows = usize::from(self.terminal.rows());
        let bottom_offset = total.saturating_sub(rows);
        bottom_offset.saturating_sub(self.terminal.viewport_row_offset())
    }

    /// Snap the viewport back to the bottom of scrollback.
    pub fn scroll_to_bottom(&mut self) {
        self.terminal.scroll_viewport(ScrollViewport::Bottom);
        self.cursor_animator.reset_snap();
        self.force_redraw = true;
    }

    /// Returns `true` when the active terminal program has enabled mouse reporting.
    pub fn captures_mouse(&self) -> bool {
        self.terminal.mouse_event_mode() != MouseEventMode::None
    }

    /// Searches scrollback + active screen for `query`, highlighting all visible
    /// matches and scrolling to reveal the active match.
    pub fn search_set_query(&mut self, query: &str, case_sensitive: bool) -> SearchStatus {
        self.search_query = query.to_owned();
        self.search_case_sensitive = case_sensitive;
        self.search_matches.clear();
        self.search_active_index = None;

        if query.is_empty() {
            self.force_redraw = true;
            return SearchStatus::default();
        }

        let needle = if case_sensitive {
            query.to_owned()
        } else {
            query.to_lowercase()
        };
        if needle.is_empty() {
            self.force_redraw = true;
            return SearchStatus::default();
        }

        let total_rows = self.terminal.total_rows();
        let cols = self.terminal.cols();
        if total_rows == 0 || cols == 0 {
            self.force_redraw = true;
            return SearchStatus::default();
        }

        let needle_chars: Vec<char> = needle.chars().collect();
        let needle_len = needle_chars.len();
        let mut raw_chars: Vec<char> = Vec::new();
        let mut raw_spans: Vec<(u16, u16)> = Vec::new();
        let mut folded_chars: Vec<char> = Vec::new();
        let mut folded_spans: Vec<(u16, u16)> = Vec::new();

        for abs_row in 0..total_rows {
            raw_chars.clear();
            raw_spans.clear();
            self.extract_row_chars_with_cols(abs_row, &mut raw_chars, &mut raw_spans);
            if raw_chars.is_empty() {
                continue;
            }
            let (line_chars, line_spans): (&[char], &[(u16, u16)]) = if case_sensitive {
                (&raw_chars, &raw_spans)
            } else {
                folded_chars.clear();
                folded_spans.clear();
                for (&ch, &span) in raw_chars.iter().zip(raw_spans.iter()) {
                    for lc in ch.to_lowercase() {
                        folded_chars.push(lc);
                        folded_spans.push(span);
                    }
                }
                (&folded_chars, &folded_spans)
            };
            if line_chars.len() < needle_len {
                continue;
            }
            let mut idx = 0usize;
            while idx + needle_len <= line_chars.len() {
                if line_chars[idx..idx + needle_len] == needle_chars[..] {
                    let start_col = line_spans[idx].0.min(cols - 1);
                    let end_col = line_spans[idx + needle_len - 1].1.min(cols - 1);
                    self.search_matches.push(SearchMatch {
                        abs_row,
                        start_col,
                        end_col,
                    });
                    idx += needle_len.max(1);
                } else {
                    idx += 1;
                }
            }
        }

        if self.search_matches.is_empty() {
            self.force_redraw = true;
            return SearchStatus::default();
        }

        // Prefer the last match visible in/before the current viewport (natural
        // for terminal logs where the newest output is at the bottom).
        let vp_end = self.terminal.viewport_row_offset() + usize::from(self.terminal.rows());
        let picked = self
            .search_matches
            .iter()
            .rposition(|m| m.abs_row < vp_end)
            .unwrap_or(self.search_matches.len() - 1);
        self.search_active_index = Some(picked);
        self.scroll_to_match(picked);
        self.force_redraw = true;
        self.search_status()
    }

    /// Advances (`forward = true`) or rewinds (`forward = false`) the active search match.
    pub fn search_step(&mut self, forward: bool) -> SearchStatus {
        let len = self.search_matches.len();
        if len == 0 {
            return SearchStatus::default();
        }
        let next = match self.search_active_index {
            Some(cur) if forward => (cur + 1) % len,
            Some(cur) => (cur + len - 1) % len,
            None => 0,
        };
        self.search_active_index = Some(next);
        self.scroll_to_match(next);
        self.force_redraw = true;
        self.search_status()
    }

    /// Clears active terminal search matches and highlights.
    pub fn search_clear(&mut self) {
        let had = !self.search_matches.is_empty() || !self.search_query.is_empty();
        self.search_query.clear();
        self.search_matches.clear();
        self.search_active_index = None;
        if had {
            self.force_redraw = true;
        }
    }

    /// Detects a URL or file path token under physical pixel coordinates `(x_px, y_px)`.
    pub fn link_at_point(&self, pos: MousePosition) -> Option<DetectedLink> {
        let cols = self.terminal.cols();
        let rows = self.terminal.rows();
        if cols == 0 || rows == 0 {
            return None;
        }
        let m = self.metrics;
        let tx = pos.x - self.padding_px.0;
        let ty = pos.y - self.padding_px.1;
        if tx < 0.0 || ty < 0.0 {
            return None;
        }
        let vis_col = (tx / m.width_px) as usize;
        let vp_row = (ty / m.height_px) as usize;
        if vis_col >= usize::from(cols) || vp_row >= usize::from(rows) {
            return None;
        }
        let col = usize::from(self.scene.visual_to_logical(vp_row as u16, vis_col as u16));
        let abs_row = (self.terminal.viewport_row_offset() + vp_row)
            .min(self.terminal.total_rows().saturating_sub(1));
        let mut chars = Vec::new();
        let mut col_spans = Vec::new();
        self.extract_row_chars_with_cols(abs_row, &mut chars, &mut col_spans);
        let char_idx = col_spans.iter().position(|&(start_c, end_c)| {
            col >= usize::from(start_c) && col <= usize::from(end_c)
        })?;
        detect_link_in_mapped_row(&chars, &col_spans, char_idx, vp_row as u16, cols)
    }

    /// Sets or clears the hovered link underline overlay. Returns `true` when changed.
    pub fn set_hover_link(&mut self, span: Option<HoverUnderline>) -> bool {
        if self.hover_link == span {
            return false;
        }
        self.hover_link = span;
        self.force_redraw = true;
        true
    }

    fn search_status(&self) -> SearchStatus {
        let total = self.search_matches.len() as u32;
        let current = self.search_active_index.map_or(0, |i| (i as u32) + 1);
        SearchStatus { total, current }
    }

    fn visible_search_highlights(&self) -> Vec<HighlightSpan> {
        if self.search_matches.is_empty() {
            return Vec::new();
        }
        let vp_start = self.terminal.viewport_row_offset();
        let vp_rows = usize::from(self.terminal.rows());
        let vp_end = vp_start.saturating_add(vp_rows);
        let active = self.search_active_index;
        let mut out = Vec::new();
        for (idx, m) in self.search_matches.iter().enumerate() {
            if m.abs_row >= vp_start && m.abs_row < vp_end {
                out.push(HighlightSpan {
                    vp_row: (m.abs_row - vp_start) as u16,
                    start_col: m.start_col,
                    end_col: m.end_col,
                    active: active == Some(idx),
                });
            }
        }
        out
    }

    fn scroll_to_match(&mut self, match_idx: usize) {
        let Some(m) = self.search_matches.get(match_idx) else {
            return;
        };
        let rows = usize::from(self.terminal.rows());
        let vp_start = self.terminal.viewport_row_offset();
        let vp_end = vp_start.saturating_add(rows);
        if m.abs_row >= vp_start && m.abs_row < vp_end {
            return;
        }
        let desired_top = m.abs_row.saturating_sub(rows / 3);
        let delta = (desired_top as isize) - (vp_start as isize);
        if delta != 0 {
            self.terminal.scroll_viewport(ScrollViewport::Delta(delta));
        }
    }

    /// Extracts a row's plain-text `char`s alongside each character's exact
    /// `(start_col, end_col)` logical terminal cell column span, properly
    /// accounting for double-width glyphs (CJK/emoji) and multi-codepoint
    /// grapheme/ZWJ clusters.
    fn extract_row_chars_with_cols(
        &self,
        abs_row: usize,
        chars: &mut Vec<char>,
        col_spans: &mut Vec<(u16, u16)>,
    ) {
        let cols = self.terminal.cols();
        if cols == 0 || abs_row >= self.terminal.total_rows() {
            return;
        }
        let Some((page, ly)) = self.terminal.resolve_screen_page(abs_row) else {
            return;
        };
        let Some(row) = page.row(ly) else {
            return;
        };
        let row_cells = page.row_cells(ly);
        let mut eff_cols = usize::from(cols).min(row_cells.len());
        while eff_cols > 0
            && !row_cells[eff_cols - 1].has_text()
            && row_cells[eff_cols - 1].wide() == CellWide::Narrow
        {
            eff_cols -= 1;
        }
        if eff_cols == 0 {
            return;
        }
        let slice = &row_cells[..eff_cols];
        if !slice.iter().any(|c| c.has_text()) {
            return;
        }
        let row_has_grapheme = row.grapheme();
        for (x, &cell) in slice.iter().enumerate() {
            match cell.wide() {
                CellWide::SpacerHead | CellWide::SpacerTail => continue,
                CellWide::Narrow | CellWide::Wide => {}
            }
            let col_start = x as u16;
            let col_end = if cell.wide() == CellWide::Wide {
                col_start.saturating_add(1).min(cols - 1)
            } else {
                col_start
            };
            let span = (col_start, col_end);
            if !cell.has_text() {
                chars.push(' ');
                col_spans.push(span);
            } else {
                chars.push(char::from_u32(cell.cp()).unwrap_or('\u{FFFD}'));
                col_spans.push(span);
                if row_has_grapheme
                    && cell.has_grapheme()
                    && let Some(suffix) = page.cell_graphemes(col_start, ly)
                {
                    for &cp in suffix {
                        chars.push(char::from_u32(cp).unwrap_or('\u{FFFD}'));
                        col_spans.push(span);
                    }
                }
            }
        }
    }

    fn size_report_size(&self) -> SizeReportSize {
        let g = self.cell_grid_size();
        SizeReportSize {
            rows: g.rows,
            columns: g.cols,
            cell_width: g.cell_width_px,
            cell_height: g.cell_height_px,
        }
    }

    fn sync_mouse_encoder_geometry(&mut self) {
        let m = self.metrics;
        let pad_x = self.padding_px.0.round() as u32;
        let pad_y = self.padding_px.1.round() as u32;
        let _ = self.mouse_encoder.set_size(MouseEncoderSize {
            screen_width: self.width_px,
            screen_height: self.height_px,
            cell_width: m.width_px.round().max(1.0) as u32,
            cell_height: m.height_px.round().max(1.0) as u32,
            padding_top: pad_y,
            padding_bottom: pad_y,
            padding_left: pad_x,
            padding_right: pad_x,
        });
    }

    fn gesture_geometry(&self) -> GestureGeometry {
        let m = self.metrics;
        GestureGeometry {
            columns: u32::from(self.terminal.cols()),
            cell_width: m.width_px.round().max(1.0) as u32,
            padding_left: self.padding_px.0.round() as u32,
            screen_height: self.height_px,
        }
    }

    fn pixel_to_screen_point(&self, pos: MousePosition) -> Option<(ScreenPoint, f64)> {
        let cols = self.terminal.cols();
        let rows = self.terminal.rows();
        if cols == 0 || rows == 0 {
            return None;
        }
        let m = self.metrics;
        let tx = (pos.x - self.padding_px.0).max(0.0);
        let ty = (pos.y - self.padding_px.1).max(0.0);
        let vis_col = ((tx / m.width_px) as u16).min(cols - 1);
        let vp_row = ((ty / m.height_px) as u16).min(rows - 1);
        let vp_offset = self.terminal.viewport_row_offset();
        let (raw_col, is_rtl) = if self.scene_viewport_offset == Some(vp_offset) {
            self.scene.visual_to_logical_dir(vp_row, vis_col)
        } else {
            (vis_col, false)
        };
        let col = raw_col.min(cols - 1);
        // Inside an RTL run (or any bidi-reordered cell), translate the pointer X
        // into the logical cell's pixel coordinate (mirroring the intra-cell offset
        // on RTL cells) so `SelectionGesture`'s half-cell edge checks agree with `pin`.
        let logical_xpos = if !is_rtl && col == vis_col {
            f64::from(pos.x)
        } else {
            let intra = (tx - f32::from(vis_col) * m.width_px).clamp(0.0, m.width_px);
            let mapped_intra = if is_rtl { m.width_px - intra } else { intra };
            f64::from(self.padding_px.0 + f32::from(col) * m.width_px + mapped_intra)
        };
        let sy = vp_offset + usize::from(vp_row);
        Some((
            ScreenPoint::new(sy.min(self.terminal.total_rows() - 1), col),
            logical_xpos,
        ))
    }
}

fn compute_grid_size(
    width_px: u32,
    height_px: u32,
    padding_px: (f32, f32),
    metrics: crate::font::CellMetrics,
) -> CellGridSize {
    let cw = metrics.width_px.round().max(1.0);
    let ch = metrics.height_px.round().max(1.0);
    let usable_w = (width_px as f32 - padding_px.0 * 2.0).max(cw);
    let usable_h = (height_px as f32 - padding_px.1 * 2.0).max(ch);
    let cols = (usable_w / cw).floor().clamp(1.0, f32::from(u16::MAX)) as u16;
    let rows = (usable_h / ch).floor().clamp(1.0, f32::from(u16::MAX)) as u16;
    CellGridSize {
        cols,
        rows,
        cell_width_px: cw as u32,
        cell_height_px: ch as u32,
    }
}

/// Scans a single terminal row (with per-character `(start_col, end_col)` cell
/// spans) for a URL or file path covering `char_idx`.
fn detect_link_in_mapped_row(
    chars: &[char],
    col_spans: &[(u16, u16)],
    char_idx: usize,
    vp_row: u16,
    max_cols: u16,
) -> Option<DetectedLink> {
    if char_idx >= chars.len() || chars.len() != col_spans.len() || chars[char_idx].is_whitespace()
    {
        return None;
    }

    // Expand to whitespace-delimited token containing `char_idx`.
    let mut start = char_idx;
    while start > 0 && !chars[start - 1].is_whitespace() {
        start -= 1;
    }
    let mut end = char_idx;
    while end + 1 < chars.len() && !chars[end + 1].is_whitespace() {
        end += 1;
    }

    // Trim surrounding wrapper delimiters (`(`, `[`, `<`, `'`, `"`, `` ` ``).
    let is_leading_wrap = |c: char| matches!(c, '(' | '[' | '{' | '<' | '\'' | '"' | '`');
    let is_trailing_punct = |c: char| {
        matches!(
            c,
            '.' | ',' | ';' | ':' | '\'' | '"' | '`' | '>' | '}' | ']'
        )
    };
    while start < end && is_leading_wrap(chars[start]) {
        start += 1;
    }
    while end > start {
        let c = chars[end];
        if is_trailing_punct(c) {
            end -= 1;
            continue;
        }
        if c == ')' {
            let opens = chars[start..=end].iter().filter(|&&ch| ch == '(').count();
            let closes = chars[start..=end].iter().filter(|&&ch| ch == ')').count();
            if closes > opens {
                end -= 1;
                continue;
            }
        }
        break;
    }

    if char_idx < start || char_idx > end {
        return None;
    }

    let token: String = chars[start..=end].iter().collect();
    let max_col = max_cols.saturating_sub(1);
    let span_start = |idx: usize| col_spans[idx].0.min(max_col);
    let span_end = |idx: usize| col_spans[idx].1.min(max_col);

    // 1. Explicit URL schemes (`https://`, `http://`, `file://`).
    for scheme in ["https://", "http://", "file://"] {
        if let Some(byte_off) = token.find(scheme) {
            let char_off = token[..byte_off].chars().count();
            let url_start = start + char_off;
            if char_idx >= url_start && char_idx <= end {
                let target = token[byte_off..].to_owned();
                if target.len() > scheme.len() {
                    return Some(DetectedLink {
                        target,
                        vp_row,
                        start_col: span_start(url_start),
                        end_col: span_end(end),
                        kind: LinkKind::Url,
                    });
                }
            }
        }
    }

    // 2. File paths (`/abs/path`, `~/path`, `./rel`, `dir/file.ext:42:10`).
    if looks_like_file_path(&token) {
        return Some(DetectedLink {
            target: token,
            vp_row,
            start_col: span_start(start),
            end_col: span_end(end),
            kind: LinkKind::FilePath,
        });
    }

    None
}

/// Scans a single narrow-cell plain-text row for a URL or file path covering `col`.
#[cfg(test)]
fn detect_link_in_row(
    row_text: &str,
    col: usize,
    vp_row: u16,
    max_cols: u16,
) -> Option<DetectedLink> {
    let chars: Vec<char> = row_text.chars().collect();
    let col_spans: Vec<(u16, u16)> = (0..chars.len()).map(|i| (i as u16, i as u16)).collect();
    detect_link_in_mapped_row(&chars, &col_spans, col, vp_row, max_cols)
}

fn looks_like_file_path(token: &str) -> bool {
    if token.len() < 3 || token.contains("://") {
        return false;
    }
    // Strip optional `:line` or `:line:col` suffix for structural validation.
    let base = strip_line_col_suffix(token);
    if base.is_empty() || base == "/" || base == "~" || base == "~/" {
        return false;
    }
    if base.starts_with("~/") || base.starts_with("./") || base.starts_with("../") {
        return base.len() > 2;
    }
    if base.starts_with('/') {
        // Require at least two non-empty segments or a filename with an extension.
        let parts: Vec<&str> = base.split('/').filter(|s| !s.is_empty()).collect();
        return parts.len() >= 2
            || parts
                .first()
                .is_some_and(|p| p.contains('.') && !p.starts_with('.'));
    }
    // Relative path like `src/server.rs` or `apps/macos-shell/Package.swift`
    if let Some((_, tail)) = base.rsplit_once('/') {
        let has_alpha = base.chars().any(|c| c.is_ascii_alphabetic());
        let valid_tail = !tail.is_empty() && tail.chars().any(|c| c.is_ascii_alphanumeric());
        return has_alpha && valid_tail;
    }
    false
}

fn strip_line_col_suffix(token: &str) -> &str {
    let mut cur = token;
    for _ in 0..2 {
        if let Some((head, tail)) = cur.rsplit_once(':')
            && !head.is_empty()
            && !tail.is_empty()
            && tail.chars().all(|c| c.is_ascii_digit())
        {
            cur = head;
        } else {
            break;
        }
    }
    cur
}

#[cfg(test)]
mod tests {
    use super::*;
    use nd7term::input::key::{Key, KeyAction};
    use std::sync::{Arc, Mutex};

    #[derive(Default)]
    struct RecordedHost {
        pty: Arc<Mutex<Vec<u8>>>,
        titles: Arc<Mutex<Vec<String>>>,
        bells: Arc<Mutex<u32>>,
        clip_read_calls: Arc<Mutex<u32>>,
    }

    impl SurfaceHost for RecordedHost {
        fn write_pty(&mut self, bytes: &[u8]) {
            self.pty.lock().unwrap().extend_from_slice(bytes);
        }
        fn title_changed(&mut self, title: &str) {
            self.titles.lock().unwrap().push(title.to_owned());
        }
        fn bell(&mut self) {
            *self.bells.lock().unwrap() += 1;
        }
        fn clipboard_read(&mut self, _location: u8) -> bool {
            *self.clip_read_calls.lock().unwrap() += 1;
            false
        }
    }

    #[test]
    fn grapheme_clustering_is_on_and_survives_a_full_reset() {
        let mut surface = Surface::new_headless(SurfaceConfig::default(), Box::new(NullHost));
        assert!(surface.terminal().get_mode(Mode::GraphemeCluster));
        surface.feed(b"\x1bc");
        assert!(surface.terminal().get_mode(Mode::GraphemeCluster));
        // An application that turns it off keeps it off until the next reset.
        surface.feed(b"\x1b[?2027l");
        assert!(!surface.terminal().get_mode(Mode::GraphemeCluster));
        surface.feed(b"\x1bc");
        assert!(surface.terminal().get_mode(Mode::GraphemeCluster));
    }

    #[test]
    fn surface_feeds_renders_encodes_input_and_selects_text() {
        let pty = Arc::new(Mutex::new(Vec::new()));
        let titles = Arc::new(Mutex::new(Vec::new()));
        let bells = Arc::new(Mutex::new(0u32));
        let host = RecordedHost {
            pty: pty.clone(),
            titles: titles.clone(),
            bells: bells.clone(),
            clip_read_calls: Arc::new(Mutex::new(0)),
        };

        let mut surface = Surface::new_headless(SurfaceConfig::default(), Box::new(host));
        // Feed title, bell, colored text, and a DA1 query.
        surface.feed(b"\x1b]0;nd7-test\x07Hello world\x07\x1b[c");
        assert_eq!(titles.lock().unwrap().as_slice(), &["nd7-test"]);
        assert_eq!(*bells.lock().unwrap(), 1);
        assert!(
            !pty.lock().unwrap().is_empty(),
            "DA1 query should emit PTY reply"
        );

        // First render draws a frame; second render skips cleanly (O(1) dirty check).
        assert!(surface.render(false).unwrap());
        assert!(!surface.render(false).unwrap());
        assert_eq!(surface.stats().frames_rendered, 1);

        // Key encoding delivers bytes via write_pty.
        pty.lock().unwrap().clear();
        let key = KeyEvent {
            action: KeyAction::Press,
            key: Key::KeyC,
            mods: mod_bits::CTRL,
            unshifted_codepoint: 'c' as u32,
            ..KeyEvent::default()
        };
        assert!(surface.handle_key(&key));
        assert_eq!(pty.lock().unwrap().as_slice(), &[0x03]);

        // Select all extracts plain text.
        surface.select_all();
        assert_eq!(surface.selection_text().as_deref(), Some("Hello world"));

        // OSC 52 clipboard read is denied by default (must never leak clipboard to PTY).
        pty.lock().unwrap().clear();
        surface.feed(b"\x1b]52;c;?\x07");
        assert!(pty.lock().unwrap().is_empty());
    }

    #[test]
    fn rtl_mouse_hit_test_maps_visual_to_logical_and_copy_stays_logical() {
        let mut surface = Surface::new_headless(SurfaceConfig::default(), Box::new(NullHost));
        // Logical cols 0='ا', 1='د', 2='ر' -> visual cols 0='ر', 1='د', 2='ا'.
        surface.feed("\u{627}\u{62F}\u{631}".as_bytes());
        assert!(surface.render(true).unwrap());

        let m = surface.metrics;
        let (pad_x, pad_y) = surface.padding_px();
        let col_pos = |vis_col: u16, frac: f32| MousePosition {
            x: pad_x + (f32::from(vis_col) + frac) * m.width_px,
            y: pad_y + 0.5 * m.height_px,
        };

        // Drag right-to-left from visual col 2 ('ا', logical 0) across visual col 1 ('د', logical 1).
        assert!(surface.handle_mouse(MouseEvent {
            action: MouseAction::Press,
            button: Some(MouseButton::Left),
            mods: 0,
            pos: col_pos(2, 0.8),
        }));
        assert!(surface.handle_mouse(MouseEvent {
            action: MouseAction::Motion,
            button: Some(MouseButton::Left),
            mods: 0,
            pos: col_pos(1, 0.2),
        }));
        assert!(surface.handle_mouse(MouseEvent {
            action: MouseAction::Release,
            button: Some(MouseButton::Left),
            mods: 0,
            pos: col_pos(1, 0.2),
        }));

        // Copy must stay in logical order ("اد"), not reversed visual order.
        assert_eq!(surface.selection_text().as_deref(), Some("\u{627}\u{62F}"));
    }

    #[test]
    fn shared_context_deduplicates_gpu_fonts_and_atlas_and_isolates_zoom() {
        let ctx = RenderContext::new();
        let cfg = SurfaceConfig {
            width_px: 640,
            height_px: 320,
            scale_factor: 2.0,
            font_size_pt: 13.0,
            ..Default::default()
        };

        let mut p1 =
            Surface::new_headless_shared(Arc::clone(&ctx), cfg.clone(), Box::new(NullHost));
        let mut p2 =
            Surface::new_headless_shared(Arc::clone(&ctx), cfg.clone(), Box::new(NullHost));

        // Same (family, size, scale) must share the exact same FontEngine instance.
        assert!(Arc::ptr_eq(&p1.fonts, &p2.fonts));
        assert_eq!(ctx.cached_font_engines(), 1);

        // Both panes must share the exact same GpuContext when a GPU is available.
        if let (Some(g1), Some(g2)) = (&p1.gpu, &p2.gpu) {
            assert!(Arc::ptr_eq(g1.shared_context(), g2.shared_context()));
        }

        // Render mixed script in pane 1, then render the exact same content in pane 2:
        // pane 2 reuses the shared atlas without growing it, and readback matches standalone.
        let sample = "Hello مَرْحَبًا 日本語 🦀";
        p1.feed(sample.as_bytes());
        assert!(p1.render(true).unwrap());
        let atlas_after_p1 = ctx.atlas_glyph_count();
        assert!(atlas_after_p1 > 0);

        p2.feed(sample.as_bytes());
        assert!(p2.render(true).unwrap());
        assert_eq!(ctx.atlas_glyph_count(), atlas_after_p1);

        // Compare pixel output against a fresh standalone surface.
        let mut standalone = Surface::new_headless(cfg, Box::new(NullHost));
        standalone.feed(sample.as_bytes());
        assert!(standalone.render(true).unwrap());
        if let (Some(px_shared), Some(px_solo)) = (p2.readback(), standalone.readback()) {
            assert_eq!(
                px_shared, px_solo,
                "shared pane pixels must match standalone"
            );
        }

        // Zooming pane 1 must not alter pane 2's font metrics or render output.
        let p2_grid_before = p2.cell_grid_size();
        let p1_grid_after = p1.set_font_size(18.0);
        assert!(p1_grid_after.cell_height_px > p2_grid_before.cell_height_px);
        assert_eq!(p2.cell_grid_size(), p2_grid_before);
        assert!(!Arc::ptr_eq(&p1.fonts, &p2.fonts));
        assert_eq!(ctx.cached_font_engines(), 2);

        assert!(p1.render(true).unwrap());
        assert!(p2.render(true).unwrap());
    }

    #[test]
    fn translucent_background_emits_premultiplied_alpha_and_crisp_opaque_foreground() {
        let cfg = SurfaceConfig {
            width_px: 320,
            height_px: 160,
            scale_factor: 2.0,
            font_size_pt: 13.0,
            ..Default::default()
        };
        let mut surface = Surface::new_headless(cfg, Box::new(NullHost));
        assert_eq!(surface.background_opacity(), 1.0);

        // Non-finite values stay safely opaque; out-of-range values clamp to [0, 1].
        surface.set_background_opacity(f32::NAN);
        assert_eq!(surface.background_opacity(), 1.0);
        surface.set_background_opacity(-0.5);
        assert_eq!(surface.background_opacity(), 0.0);
        surface.set_background_opacity(0.5);
        assert_eq!(surface.background_opacity(), 0.5);

        // Row 0: crisp bright foreground glyphs ("MMMM") + explicit red SGR background ("  ").
        // Row 3+: untouched default background (must be premultiplied translucent at alpha ~0.5).
        surface.feed(b"\x1b[?25l\x1b[1;1HMMMM \x1b[41m  \x1b[0m");
        assert!(surface.render(true).unwrap());

        let Some((w, h, pixels)) = surface.readback() else {
            // Headless CI without GPU adapter skips readback.
            return;
        };
        let px_at = |x: u32, y: u32| -> [u8; 4] {
            let off = ((y * w + x) * 4) as usize;
            [
                pixels[off],
                pixels[off + 1],
                pixels[off + 2],
                pixels[off + 3],
            ]
        };

        // 1. Default background near the bottom-right corner must have alpha ~128 (< 255)
        //    and premultiplied BGRA channels (each color channel <= alpha).
        let bg = px_at(w - 10, h - 10);
        assert!(
            (120..=135).contains(&bg[3]),
            "expected translucent default bg alpha ~128 at opacity=0.5, got BGRA={bg:?}"
        );
        assert!(
            bg[0] <= bg[3] && bg[1] <= bg[3] && bg[2] <= bg[3],
            "default bg must be premultiplied (RGB <= A), got BGRA={bg:?}"
        );

        // 2. Foreground glyphs in row 0 cols 0..4 must contain crisp, opaque pixels (alpha >= 245)
        //    with bright foreground luminance.
        let m = surface.metrics;
        let (pad_x, pad_y) = surface.padding_px();
        let gx0 = pad_x as u32;
        let gy0 = pad_y as u32;
        let gw = (m.width_px * 4.0) as u32;
        let gh = m.height_px as u32;
        let mut opaque_bright_glyph_px = 0usize;
        for y in gy0..(gy0 + gh).min(h) {
            for x in gx0..(gx0 + gw).min(w) {
                let p = px_at(x, y);
                if p[3] >= 245 && p[2] >= 200 && p[1] >= 200 && p[0] >= 200 {
                    opaque_bright_glyph_px += 1;
                }
            }
        }
        assert!(
            opaque_bright_glyph_px > 50,
            "expected crisp opaque foreground glyph pixels over translucent bg, got {opaque_bright_glyph_px}"
        );

        // 3. Explicit SGR red background (col 5..7, row 0) must stay fully opaque (alpha == 255).
        let sgr_x = (pad_x + 5.5 * m.width_px) as u32;
        let sgr_y = (pad_y + 0.5 * m.height_px) as u32;
        let sgr_px = px_at(sgr_x, sgr_y);
        assert_eq!(
            sgr_px[3], 255,
            "explicit SGR background must remain fully opaque, got BGRA={sgr_px:?}"
        );
        assert!(
            sgr_px[2] > sgr_px[0] && sgr_px[2] > sgr_px[1],
            "explicit SGR red background should remain red, got BGRA={sgr_px:?}"
        );

        // 4. Setting opacity back to 1.0 must restore full alpha=255 everywhere.
        surface.set_background_opacity(1.0);
        assert!(surface.render(false).unwrap());
        let (_, _, opaque_px) = surface.readback().unwrap();
        assert!(
            opaque_px.as_chunks::<4>().0.iter().all(|p| p[3] == 255),
            "opacity=1.0 must keep alpha=255 on every pixel"
        );
    }

    #[test]
    fn link_detection_finds_urls_and_file_paths() {
        let url_row = "See (https://nd7.dev/docs_(v1)). and ignore plain words";
        let hit = detect_link_in_row(url_row, 12, 0, 80).expect("should detect URL");
        assert_eq!(hit.kind, LinkKind::Url);
        assert_eq!(hit.target, "https://nd7.dev/docs_(v1)");

        let path_row = "error in src/server.rs:42:10 while building";
        let path_hit = detect_link_in_row(path_row, 15, 2, 80).expect("should detect file path");
        assert_eq!(path_hit.kind, LinkKind::FilePath);
        assert_eq!(path_hit.target, "src/server.rs:42:10");

        let home_row = "open ~/.config/aim/config.toml now";
        let home_hit = detect_link_in_row(home_row, 10, 1, 80).expect("should detect ~/ path");
        assert_eq!(home_hit.kind, LinkKind::FilePath);
        assert_eq!(home_hit.target, "~/.config/aim/config.toml");

        assert!(detect_link_in_row("plain hello world", 7, 0, 80).is_none());
    }

    #[test]
    fn scrollback_search_scroll_offset_and_mouse_capture() {
        let mut surface = Surface::new_headless(
            SurfaceConfig {
                width_px: 400,
                height_px: 200,
                scale_factor: 1.0,
                ..SurfaceConfig::default()
            },
            Box::new(NullHost),
        );
        assert!(!surface.captures_mouse());
        surface.feed(b"\x1b[?1000h");
        assert!(surface.captures_mouse());
        surface.feed(b"\x1b[?1000l");
        assert!(!surface.captures_mouse());

        for i in 0..80 {
            let line = if i == 5 || i == 40 || i == 75 {
                format!("line {i}: NEEDLE_TOKEN here\r\n")
            } else {
                format!("line {i}: filler\r\n")
            };
            surface.feed(line.as_bytes());
        }
        assert_eq!(surface.scroll_lines_above_bottom(), 0);

        let st = surface.search_set_query("needle_token", false);
        assert_eq!(st.total, 3);
        assert_eq!(st.current, 3);

        // Step backward to an earlier match in scrollback.
        let prev = surface.search_step(false);
        assert_eq!(prev.total, 3);
        assert_eq!(prev.current, 2);
        assert!(surface.scroll_lines_above_bottom() > 0);

        // Snap back to bottom and clear search.
        surface.scroll_to_bottom();
        assert_eq!(surface.scroll_lines_above_bottom(), 0);
        surface.search_clear();
        assert_eq!(surface.search_step(true).total, 0);
    }

    #[test]
    fn smooth_cursor_animates_across_frames_and_settles_cleanly() {
        use crate::cursor_anim::CursorAnimStyle;

        let mut surface = Surface::new_headless(
            SurfaceConfig {
                width_px: 480,
                height_px: 160,
                scale_factor: 2.0,
                ..SurfaceConfig::default()
            },
            Box::new(NullHost),
        );
        surface.set_cursor_animation(CursorAnimConfig {
            style: CursorAnimStyle::Smear,
            duration_ms: 80.0,
            trail_length: 0.6,
            animate_typing: true,
        });

        // Initial render snaps cleanly to col 20.
        surface.feed(b"echo hello world foo");
        assert!(surface.render(true).expect("initial render"));
        assert!(!surface.is_cursor_animating());
        let before_jump = surface.readback();

        // Simulate Option+Backspace jumping back to col 5.
        surface.feed(b"\x1b[1;6H\x1b[K");
        assert!(surface.render(false).expect("jump render"));
        assert!(
            surface.is_cursor_animating(),
            "multi-cell jump should start smooth cursor animation"
        );

        // Advance time slightly and verify an animation-only render runs and changes pixels.
        std::thread::sleep(std::time::Duration::from_millis(16));
        assert!(surface.render(false).expect("mid-flight animation render"));
        let mid_flight = surface.readback();
        if let (Some(a), Some(b)) = (&before_jump, &mid_flight) {
            assert_ne!(
                a.2, b.2,
                "mid-flight frame should differ from pre-jump frame"
            );
        }

        // Let the animation finish and settle cleanly.
        for _ in 0..20 {
            if !surface.is_cursor_animating() {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(12));
            let _ = surface.render(false).expect("settle step");
        }
        assert!(
            !surface.is_cursor_animating(),
            "cursor animation should settle cleanly"
        );
        // Once settled with no dirty terminal output, render(false) is a no-op.
        assert!(!surface.render(false).expect("idle render"));
    }

    #[test]
    fn shift_drag_selection_latches_when_shift_released_mid_drag() {
        use std::sync::{Arc, Mutex};

        struct RecordingHost(Arc<Mutex<Vec<u8>>>);
        impl SurfaceHost for RecordingHost {
            fn write_pty(&mut self, bytes: &[u8]) {
                self.0.lock().unwrap().extend_from_slice(bytes);
            }
        }

        let pty = Arc::new(Mutex::new(Vec::new()));
        let mut surface = Surface::new_headless(
            SurfaceConfig {
                width_px: 400,
                height_px: 200,
                scale_factor: 1.0,
                ..SurfaceConfig::default()
            },
            Box::new(RecordingHost(Arc::clone(&pty))),
        );
        surface.feed(b"hello world from nd7\r\n");
        // Enable button-event mouse tracking + SGR extended encoding.
        surface.feed(b"\x1b[?1002h\x1b[?1006h");
        pty.lock().unwrap().clear();

        let m = surface.metrics;
        let y = surface.padding_px.1 + 0.5 * m.height_px;
        let x1 = surface.padding_px.0 + 0.5 * m.width_px;
        let x2 = surface.padding_px.0 + 5.5 * m.width_px;

        // 1. Shift+Left press starts local selection; releasing Shift before
        //    drag + release must NOT leak motion/release into PTY and must
        //    keep the local selection intact.
        surface.handle_mouse(MouseEvent {
            action: MouseAction::Press,
            button: Some(MouseButton::Left),
            mods: mod_bits::SHIFT,
            pos: MousePosition { x: x1, y },
        });
        surface.handle_mouse(MouseEvent {
            action: MouseAction::Motion,
            button: Some(MouseButton::Left),
            mods: 0,
            pos: MousePosition { x: x2, y },
        });
        surface.handle_mouse(MouseEvent {
            action: MouseAction::Release,
            button: Some(MouseButton::Left),
            mods: 0,
            pos: MousePosition { x: x2, y },
        });

        assert!(
            pty.lock().unwrap().is_empty(),
            "releasing Shift mid-drag must not leak mouse bytes to PTY"
        );
        assert!(
            !surface.left_button_down,
            "local left_button_down must clear on release even after Shift is released"
        );
        let selected = surface
            .selection_text()
            .expect("shift-drag selection should be preserved");
        assert!(selected.contains("hello"), "got selection: {selected:?}");

        // 2. Normal Left press (no Shift) routes to PTY; holding Shift before
        //    releasing must still deliver the release to PTY.
        pty.lock().unwrap().clear();
        surface.handle_mouse(MouseEvent {
            action: MouseAction::Press,
            button: Some(MouseButton::Left),
            mods: 0,
            pos: MousePosition { x: x1, y },
        });
        surface.handle_mouse(MouseEvent {
            action: MouseAction::Release,
            button: Some(MouseButton::Left),
            mods: mod_bits::SHIFT,
            pos: MousePosition { x: x1, y },
        });
        let pty_str = String::from_utf8_lossy(&pty.lock().unwrap()).into_owned();
        assert!(pty_str.contains('M'), "expected PTY press, got {pty_str:?}");
        assert!(
            pty_str.contains('m'),
            "expected PTY release even when Shift held on up, got {pty_str:?}"
        );
        assert!(!surface.left_mouse_in_pty);
    }

    #[test]
    fn wide_chars_and_zwj_clusters_align_search_highlights_and_link_hit_testing() {
        let mut surface = Surface::new_headless(
            SurfaceConfig {
                width_px: 800,
                height_px: 200,
                scale_factor: 1.0,
                ..SurfaceConfig::default()
            },
            Box::new(NullHost),
        );
        // Row 0: "✅ src/server.rs:42"   ('✅' cols 0..=1, ' ' col 2, path cols 3..=18)
        // Row 1: "👨‍👩‍👧‍👦 https://example.com" (ZWJ emoji cols 0..=1, ' ' col 2, url cols 3..=21)
        // Row 2: "日本語 hello"           ('日' 0..=1, '本' 2..=3, '語' 4..=5, ' ' 6, "hello" 7..=11)
        surface.feed(
            "✅ src/server.rs:42\r\n👨\u{200D}👩\u{200D}👧\u{200D}👦 https://example.com\r\n日本語 hello"
                .as_bytes(),
        );
        assert!(surface.render(true).expect("initial render"));

        let m = surface.metrics;
        let cell_pos = |row: usize, col: usize| MousePosition {
            x: surface.padding_px.0 + (col as f32 + 0.5) * m.width_px,
            y: surface.padding_px.1 + (row as f32 + 0.5) * m.height_px,
        };

        // 1. Link hit-testing after double-width emoji (including rightmost cell of link!).
        let path_start = surface
            .link_at_point(cell_pos(0, 3))
            .expect("should hit path at col 3");
        assert_eq!(path_start.kind, LinkKind::FilePath);
        assert_eq!(path_start.target, "src/server.rs:42");
        assert_eq!((path_start.start_col, path_start.end_col), (3, 18));

        let path_end = surface
            .link_at_point(cell_pos(0, 18))
            .expect("should hit rightmost cell of path at col 18");
        assert_eq!(path_end.target, "src/server.rs:42");
        assert_eq!((path_end.start_col, path_end.end_col), (3, 18));

        // 2. Link hit-testing after multi-codepoint ZWJ emoji cluster (7 chars in 2 cells).
        let url_hit = surface
            .link_at_point(cell_pos(1, 3))
            .expect("should hit URL at col 3 after ZWJ emoji");
        assert_eq!(url_hit.kind, LinkKind::Url);
        assert_eq!(url_hit.target, "https://example.com");
        assert_eq!((url_hit.start_col, url_hit.end_col), (3, 21));

        let url_tail = surface
            .link_at_point(cell_pos(1, 21))
            .expect("should hit rightmost cell of URL at col 21");
        assert_eq!(url_tail.target, "https://example.com");

        // 3. Search highlight columns after CJK double-width prefix.
        let st = surface.search_set_query("hello", false);
        assert_eq!(st.total, 1);
        assert_eq!(surface.search_matches[0].start_col, 7);
        assert_eq!(surface.search_matches[0].end_col, 11);

        // 4. Searching for CJK text itself spans all 6 cells (0..=5), not 0..=2.
        let st_cjk = surface.search_set_query("日本語", false);
        assert_eq!(st_cjk.total, 1);
        assert_eq!(surface.search_matches[0].start_col, 0);
        assert_eq!(surface.search_matches[0].end_col, 5);
    }

    #[test]
    fn scroll_while_selecting_extends_selection_and_preserves_word_line_and_rect_modes() {
        let mut surface = Surface::new_headless(
            SurfaceConfig {
                width_px: 480,
                height_px: 180,
                scale_factor: 1.0,
                ..SurfaceConfig::default()
            },
            Box::new(NullHost),
        );
        for i in 0..80 {
            let line = format!("row-{i:02} alpha beta gamma\r\n");
            surface.feed(line.as_bytes());
        }
        assert!(surface.render(true).unwrap());

        let m = surface.metrics;
        let (pad_x, pad_y) = surface.padding_px;
        let cell_pos = |vp_row: usize, col: usize| MousePosition {
            x: pad_x + (col as f32 + 0.5) * m.width_px,
            y: pad_y + (vp_row as f32 + 0.5) * m.height_px,
        };
        let rows = usize::from(surface.terminal.rows());
        assert!(rows >= 5, "expected at least 5 visible rows, got {rows}");

        // 1. Single-click press at bottom-ish row, then scroll up 12 lines -> extends selection upward.
        let anchor_pos = cell_pos(rows - 2, 10);
        let top_edge_pos = MousePosition {
            x: pad_x + 2.0 * m.width_px,
            y: 0.0,
        };
        assert!(surface.handle_mouse(MouseEvent {
            action: MouseAction::Press,
            button: Some(MouseButton::Left),
            mods: 0,
            pos: anchor_pos,
        }));
        assert!(surface.handle_scroll(-12, 0, top_edge_pos));
        let sel_up = surface
            .selection_text()
            .expect("scrolling up while left button down should create/extend selection");
        assert!(
            sel_up.lines().count() >= 12,
            "expected selection spanning >= 12 lines, got {:?}",
            sel_up
        );

        // Scrolling back down 6 lines shrinks selection live.
        assert!(surface.handle_scroll(6, 0, top_edge_pos));
        let sel_shrunk = surface
            .selection_text()
            .expect("selection should remain active after scrolling back down");
        assert!(
            sel_shrunk.lines().count() < sel_up.lines().count(),
            "scrolling down should shrink selection ({} vs {})",
            sel_shrunk.lines().count(),
            sel_up.lines().count()
        );

        // Release finishes gesture; scrolling further does not change selection.
        assert!(surface.handle_mouse(MouseEvent {
            action: MouseAction::Release,
            button: Some(MouseButton::Left),
            mods: 0,
            pos: top_edge_pos,
        }));
        let after_release = surface.selection_text();
        assert!(surface.handle_scroll(-5, 0, top_edge_pos));
        assert_eq!(surface.selection_text(), after_release);

        // 2. Double-click (word granularity) + scroll preserves whole words.
        surface.scroll_to_bottom();
        let word_pos = cell_pos(rows - 2, 8); // inside "alpha"
        surface.handle_mouse(MouseEvent {
            action: MouseAction::Press,
            button: Some(MouseButton::Left),
            mods: 0,
            pos: word_pos,
        });
        surface.handle_mouse(MouseEvent {
            action: MouseAction::Release,
            button: Some(MouseButton::Left),
            mods: 0,
            pos: word_pos,
        });
        surface.handle_mouse(MouseEvent {
            action: MouseAction::Press,
            button: Some(MouseButton::Left),
            mods: 0,
            pos: word_pos,
        });
        assert_eq!(surface.selection_text().as_deref(), Some("alpha"));
        assert!(surface.handle_scroll(-4, 0, word_pos));
        let word_scrolled = surface
            .selection_text()
            .expect("double-click + scroll should extend word selection");
        assert!(
            word_scrolled.starts_with("alpha") && word_scrolled.ends_with("alpha"),
            "word boundaries should be preserved across scroll, got {word_scrolled:?}"
        );
        surface.handle_mouse(MouseEvent {
            action: MouseAction::Release,
            button: Some(MouseButton::Left),
            mods: 0,
            pos: word_pos,
        });

        // 3. Alt/Option + scroll extends rectangular selection (each row keeps fixed column slice).
        surface.scroll_to_bottom();
        let rect_start = cell_pos(rows - 2, 0);
        let rect_end = cell_pos(rows - 2, 5);
        surface.handle_mouse(MouseEvent {
            action: MouseAction::Press,
            button: Some(MouseButton::Left),
            mods: mod_bits::ALT,
            pos: rect_start,
        });
        assert!(surface.handle_scroll(-3, mod_bits::ALT, rect_end));
        let rect_text = surface
            .selection_text()
            .expect("Alt+scroll should create rectangular selection");
        let rect_lines: Vec<&str> = rect_text.lines().collect();
        assert_eq!(rect_lines.len(), 4, "got rect lines: {rect_lines:?}");
        for line in &rect_lines {
            assert!(
                line.starts_with("row-") && line.len() <= 6,
                "each rectangular line should only span cols 0..=5, got {line:?}"
            );
        }
        surface.handle_mouse(MouseEvent {
            action: MouseAction::Release,
            button: Some(MouseButton::Left),
            mods: mod_bits::ALT,
            pos: rect_end,
        });

        // 4. Scrolling past the bottom limit when already at bottom returns false (no-op).
        surface.scroll_to_bottom();
        assert!(!surface.handle_scroll(5, 0, rect_end));
    }

    #[test]
    fn shift_selection_scroll_bypasses_pty_mouse_reporting_and_alt_screen_arrows() {
        let pty = Arc::new(Mutex::new(Vec::new()));
        let host = RecordedHost {
            pty: Arc::clone(&pty),
            ..RecordedHost::default()
        };
        let mut surface = Surface::new_headless(
            SurfaceConfig {
                width_px: 480,
                height_px: 180,
                scale_factor: 1.0,
                ..SurfaceConfig::default()
            },
            Box::new(host),
        );
        for i in 0..60 {
            surface.feed(format!("log-line-{i:02}\r\n").as_bytes());
        }
        // Enable mouse tracking + SGR encoding on primary screen.
        surface.feed(b"\x1b[?1002h\x1b[?1006h");
        assert!(surface.render(true).unwrap());
        pty.lock().unwrap().clear();

        let m = surface.metrics;
        let pos = MousePosition {
            x: surface.padding_px.0 + 4.5 * m.width_px,
            y: surface.padding_px.1 + 3.5 * m.height_px,
        };

        // 1. Shift+Press starts local selection; scrolling even after releasing Shift
        //    scrolls local scrollback and must NOT leak wheel bytes to the PTY.
        surface.handle_mouse(MouseEvent {
            action: MouseAction::Press,
            button: Some(MouseButton::Left),
            mods: mod_bits::SHIFT,
            pos,
        });
        assert!(surface.handle_scroll(-10, 0, pos));
        assert!(
            pty.lock().unwrap().is_empty(),
            "scrolling during local Shift-drag selection must not emit PTY wheel bytes"
        );
        assert_eq!(surface.scroll_lines_above_bottom(), 10);
        assert!(surface.selection_text().is_some());

        // 2. Focus loss clears left_button_down so subsequent scroll resumes PTY routing.
        surface.handle_focus(false);
        assert!(!surface.left_button_down);
        assert!(surface.handle_scroll(-2, 0, pos));
        assert!(
            !pty.lock().unwrap().is_empty(),
            "after focus loss clears drag, wheel should route to PTY mouse mode again"
        );

        // 3. Alternate screen + local Shift-drag: scroll returns false and emits no arrows.
        surface.feed(b"\x1b[?1002l\x1b[?1049hAlt screen content\r\n");
        pty.lock().unwrap().clear();
        surface.handle_mouse(MouseEvent {
            action: MouseAction::Press,
            button: Some(MouseButton::Left),
            mods: mod_bits::SHIFT,
            pos,
        });
        assert!(!surface.handle_scroll(-3, 0, pos));
        assert!(
            pty.lock().unwrap().is_empty(),
            "alternate screen scroll during local drag must not inject arrow keys"
        );
        surface.handle_mouse(MouseEvent {
            action: MouseAction::Release,
            button: Some(MouseButton::Left),
            mods: 0,
            pos,
        });
    }

    #[test]
    fn stale_rtl_row_bidi_map_is_not_applied_after_scroll_before_rerender() {
        let mut surface = Surface::new_headless(
            SurfaceConfig {
                width_px: 480,
                height_px: 120,
                scale_factor: 1.0,
                ..SurfaceConfig::default()
            },
            Box::new(NullHost),
        );
        // Earlier scrollback rows are plain LTR; the bottom viewport row 0 is RTL.
        for i in 0..30 {
            surface.feed(format!("LTR-{i:02}-abcdefgh\r\n").as_bytes());
        }
        surface.feed("\x1b[1;1H\u{627}\u{62F}\u{631}".as_bytes());
        assert!(surface.render(true).unwrap());

        let m = surface.metrics;
        let row0_col0 = MousePosition {
            x: surface.padding_px.0 + 0.5 * m.width_px,
            y: surface.padding_px.1 + 0.5 * m.height_px,
        };
        // Scroll up into LTR scrollback WITHOUT calling render() yet.
        assert!(surface.handle_scroll(-10, 0, row0_col0));
        let (pin, _) = surface
            .pixel_to_screen_point(row0_col0)
            .expect("should map pixel to screen point");
        assert_eq!(
            pin.x, 0,
            "newly scrolled-in LTR row col 0 must map to logical col 0, not stale RTL col 2"
        );
    }
}
