//! High-level terminal rendering [`Surface`] tying together `nd7term::Terminal`,
//! `RenderState`, `SelectionGesture`, `FontEngine`, `GlyphAtlas`, `Scene`, and `GpuRenderer`.

use std::sync::{Arc, Mutex};
use std::time::Instant;

use nd7term::clipboard::{ClipboardReadRequest, ClipboardWriteReply, ClipboardWriteRequest};
use nd7term::formatter::{Format, FormatterOptions, extras, format_terminal};
use nd7term::grid::{ColorScheme, Effects, MouseEventMode};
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
use crate::font::{CellMetrics, FontEngine};
use crate::gpu::GpuRenderer;
use crate::scene::{CursorCell, Scene, cursor_cell};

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

/// Adapter bridging `nd7term::Effects` to [`SurfaceHost`] with safe policy defaults.
struct HostEffects<'a> {
    host: &'a mut dyn SurfaceHost,
    size: SizeReportSize,
    render_held: &'a mut bool,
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
        Some(nd7term::grid::DeviceAttributes::default())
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
    force_redraw: bool,
    option_as_alt: OptionAsAlt,
    origin_instant: Instant,
    left_button_down: bool,
    stats: FrameStats,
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
            force_redraw: true,
            option_as_alt: config.option_as_alt,
            origin_instant: Instant::now(),
            left_button_down: false,
            stats: FrameStats::default(),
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
        };
        let _ = self.terminal.resize_with_effects(
            grid.cols,
            grid.rows,
            Some((grid.cell_width_px, grid.cell_height_px)),
            &mut effects,
        );
        self.sync_mouse_encoder_geometry();
        self.force_redraw = true;
        grid
    }

    /// Render a frame if dirty (or if `force` is true). Returns `true` if a frame was rendered.
    pub fn render(&mut self, force: bool) -> Result<bool, String> {
        if self.render_held && !force {
            return Ok(false);
        }
        self.render_state.update(&mut self.terminal);
        let dirty = self.render_state.dirty() != RenderDirty::False || self.force_redraw || force;
        if !dirty {
            return Ok(false);
        }

        let t0 = Instant::now();
        let atlas_glyphs = {
            let mut fonts = self.fonts.lock().unwrap_or_else(|e| e.into_inner());
            let mut atlas = self
                .context
                .atlas()
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            fonts.sync_atlas(&atlas);
            self.scene.build(
                &self.render_state,
                &mut fonts,
                &mut atlas,
                self.focused,
                self.padding_px,
            );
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
        self.stats.rects_drawn = self.scene.rects.len() as u32;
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

        if mouse_mode != MouseEventMode::None && !shift_held {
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
        let Some((pin, logical_xpos)) = self.pixel_to_screen_point(event.pos) else {
            return false;
        };
        let geom = self.gesture_geometry();
        match event.action {
            MouseAction::Press if event.button == Some(MouseButton::Left) => {
                self.left_button_down = true;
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
            MouseAction::Motion if self.left_button_down => {
                let rect_mode = (event.mods & mod_bits::ALT) != 0;
                if let Some(s) = self.selection_gesture.drag(
                    &self.terminal,
                    GestureDrag {
                        pin,
                        xpos: logical_xpos,
                        ypos: f64::from(event.pos.y),
                        rectangle: rect_mode,
                        word_boundary_codepoints: DEFAULT_WORD_BOUNDARIES,
                        geometry: geom,
                    },
                ) {
                    self.terminal.set_selection(s);
                    self.force_redraw = true;
                }
                true
            }
            MouseAction::Release if event.button == Some(MouseButton::Left) => {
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
    pub fn handle_scroll(&mut self, delta_lines: i32, mods: u16, pos: MousePosition) -> bool {
        if delta_lines == 0 {
            return false;
        }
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

        self.terminal.scroll_viewport(ScrollViewport::Delta(
            isize::try_from(delta_lines).unwrap_or(0),
        ));
        self.force_redraw = true;
        true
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
        let (raw_col, is_rtl) = self.scene.visual_to_logical_dir(vp_row, vis_col);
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
        let sy = self.terminal.viewport_row_offset() + usize::from(vp_row);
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
}
