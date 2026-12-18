//! Smooth GPU cursor animation engine using 4-corner critically-damped springs.
//!
//! Supports four modes:
//! - [`CursorAnimStyle::Off`]: classic instant grid snap (zero animation frames).
//! - [`CursorAnimStyle::Glide`]: uniform critically-damped spring glide across
//!   position and cursor dimensions (Rex "Smooth Movement" / Ghostty glide).
//! - [`CursorAnimStyle::Smear`]: directional 4-corner spring where leading
//!   corners snap ahead and trailing corners follow (Neovide / Rex "Warp").
//! - [`CursorAnimStyle::Comet`]: crisp fast-gliding cursor head paired with a
//!   translucent trailing smear wake (Kitty `cursor_trail` / Rex "Comet").

use std::time::{Duration, Instant};

use bytemuck::{Pod, Zeroable};
use nd7term::ScreenId;
use nd7term::render::RenderCursorStyle;

/// Default animation duration in milliseconds.
pub const DEFAULT_DURATION_MS: f32 = 100.0;
/// Minimum clamped animation duration in milliseconds.
pub const MIN_DURATION_MS: f32 = 20.0;
/// Maximum clamped animation duration in milliseconds.
pub const MAX_DURATION_MS: f32 = 300.0;
/// Default directional trail stretch factor (`0.0..=1.0`).
pub const DEFAULT_TRAIL_LENGTH: f32 = 0.55;

/// Grace window for brief `DECTCEM` hide/show redraw flickers (`?25l` ... `?25h`).
/// Shells and TUIs routinely hide the cursor for a few milliseconds while
/// redrawing a prompt line; keeping the previous position across brief hides
/// preserves smooth motion on `Option+Backspace` and word jumps.
const HIDDEN_GRACE_WINDOW: Duration = Duration::from_millis(200);

/// Maximum timestep fed into a single spring integration step (prevents
/// huge jumps after window hide / sleep while staying responsive).
const MAX_STEP_DT_SECS: f32 = 0.05;

/// Critically-damped spring angular frequency multiplier so the spring reaches
/// ~99.0% settled at `t = duration` (`e^-6.64 * (1 + 6.64) ≈ 0.01`).
const SETTLE_OMEGA_FACTOR: f32 = 6.64;

/// Position tolerance in physical pixels for declaring the spring settled.
const SETTLE_POS_EPS_PX: f32 = 0.25;

/// Velocity tolerance in physical pixels/sec for declaring the spring settled.
const SETTLE_VEL_EPS_PX_PER_SEC: f32 = 1.0;

/// Scale factor applied to `duration_ms` for 1-cell moves (normal typing) so
/// rapid typing remains snappy while multi-cell jumps feel fluid.
const TYPING_DURATION_SCALE: f32 = 0.55;

/// Base alpha of the translucent wake quad in [`CursorAnimStyle::Comet`].
const COMET_TRAIL_ALPHA: f32 = 0.36;

/// Built-in cursor animation effect.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum CursorAnimStyle {
    /// Disabled: instant grid snap.
    #[default]
    Off = 0,
    /// Smooth critically-damped glide of position and dimensions.
    Glide = 1,
    /// Directional 4-corner stretch/smear toward the destination cell.
    Smear = 2,
    /// Fast gliding cursor head with a translucent fading trail wake.
    Comet = 3,
}

impl CursorAnimStyle {
    /// Convert from an integer discriminant (`0..=3`), defaulting to [`Self::Off`].
    pub fn from_u32(v: u32) -> Self {
        match v {
            1 => Self::Glide,
            2 => Self::Smear,
            3 => Self::Comet,
            _ => Self::Off,
        }
    }
}

/// User-configurable parameters for smooth cursor animation.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct CursorAnimConfig {
    pub style: CursorAnimStyle,
    /// Nominal settle duration in milliseconds (`20.0..=300.0`).
    pub duration_ms: f32,
    /// Directional trailing stretch factor (`0.0..=1.0`, used by `Smear` and `Comet`).
    pub trail_length: f32,
    /// Whether 1-cell movements (normal typing/backspace) animate smoothly.
    /// When `false`, only multi-cell jumps animate (similar to Kitty's threshold).
    pub animate_typing: bool,
}

impl Default for CursorAnimConfig {
    fn default() -> Self {
        Self {
            style: CursorAnimStyle::Off,
            duration_ms: DEFAULT_DURATION_MS,
            trail_length: DEFAULT_TRAIL_LENGTH,
            animate_typing: true,
        }
    }
}

impl CursorAnimConfig {
    /// Return a sanitized copy with finite, clamped numeric parameters.
    pub fn sanitized(self) -> Self {
        let duration_ms = if self.duration_ms.is_finite() {
            self.duration_ms.clamp(MIN_DURATION_MS, MAX_DURATION_MS)
        } else {
            DEFAULT_DURATION_MS
        };
        let trail_length = if self.trail_length.is_finite() {
            self.trail_length.clamp(0.0, 1.0)
        } else {
            DEFAULT_TRAIL_LENGTH
        };
        Self {
            style: self.style,
            duration_ms,
            trail_length,
            animate_typing: self.animate_typing,
        }
    }

    #[inline]
    pub fn is_enabled(&self) -> bool {
        self.style != CursorAnimStyle::Off
    }
}

/// GPU instance for Pass 1b (anti-aliased convex cursor / smear quad).
#[repr(C)]
#[derive(Debug, Clone, Copy, Pod, Zeroable, PartialEq)]
pub struct CursorQuadInstance {
    /// Top-left corner in physical pixels.
    pub p0: [f32; 2],
    /// Top-right corner in physical pixels.
    pub p1: [f32; 2],
    /// Bottom-right corner in physical pixels.
    pub p2: [f32; 2],
    /// Bottom-left corner in physical pixels.
    pub p3: [f32; 2],
    /// Linear RGBA color.
    pub color: [f32; 4],
}

impl CursorQuadInstance {
    #[inline]
    pub fn from_rect(x: f32, y: f32, w: f32, h: f32, color: [f32; 4]) -> Self {
        Self {
            p0: [x, y],
            p1: [x + w, y],
            p2: [x + w, y + h],
            p3: [x, y + h],
            color,
        }
    }

    #[inline]
    pub fn from_corners(corners: [[f32; 2]; 4], color: [f32; 4]) -> Self {
        Self {
            p0: corners[0],
            p1: corners[1],
            p2: corners[2],
            p3: corners[3],
            color,
        }
    }
}

/// Target cursor placement resolved in physical surface pixels for one frame.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct CursorTarget {
    /// Visual column in the viewport.
    pub col: u16,
    /// Viewport row from top.
    pub row: u16,
    /// Exact rendered shape pixel rectangle `(x, y, w, h)` for the active cursor style.
    pub x: f32,
    pub y: f32,
    pub w: f32,
    pub h: f32,
    pub style: RenderCursorStyle,
    /// Linear RGBA cursor color.
    pub color: [f32; 4],
}

impl CursorTarget {
    /// Compute the rendered pixel rectangle `(x, y, w, h)` for a cursor cell and style,
    /// matching [`crate::scene::Scene::build`]'s static cursor geometry exactly.
    #[inline]
    pub fn shape_rect(
        cell_x: f32,
        cell_y: f32,
        cell_span_w: f32,
        single_cw: f32,
        ch: f32,
        stroke: f32,
        style: RenderCursorStyle,
    ) -> (f32, f32, f32, f32) {
        match style {
            RenderCursorStyle::Block | RenderCursorStyle::BlockHollow => {
                (cell_x, cell_y, cell_span_w, ch)
            }
            RenderCursorStyle::Bar => (cell_x, cell_y, (stroke * 2.0).min(single_cw), ch),
            RenderCursorStyle::Underline => {
                let h = (stroke * 2.0).min(ch);
                (cell_x, cell_y + ch - h, cell_span_w, h)
            }
        }
    }

    #[inline]
    fn corners(&self) -> [[f32; 2]; 4] {
        rect_corners(self.x, self.y, self.w, self.h)
    }

    #[inline]
    fn center(&self) -> [f32; 2] {
        [self.x + self.w * 0.5, self.y + self.h * 0.5]
    }
}

/// Frame context used to detect non-movement transitions that must snap immediately.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct CursorAnimContext {
    pub screen: ScreenId,
    pub scroll_above_bottom: usize,
    pub focused: bool,
    pub cell_width_px: f32,
    pub cell_height_px: f32,
    pub padding_px: (f32, f32),
    pub stroke_px: f32,
}

#[derive(Debug, Clone, Copy, Default)]
struct CornerSpring {
    pos: [f32; 2],
    vel: [f32; 2],
    omega: f32,
}

impl CornerSpring {
    #[inline]
    fn snap(&mut self, pos: [f32; 2]) {
        self.pos = pos;
        self.vel = [0.0, 0.0];
    }

    /// Integrate one axis using the exact analytical critically-damped harmonic
    /// oscillator (`zeta = 1`), unconditionally stable for any `dt > 0`.
    #[inline]
    fn step_axis(pos: f32, vel: f32, target: f32, omega: f32, dt: f32) -> (f32, f32) {
        let delta = pos - target;
        let exp = (-omega * dt).exp();
        let temp = vel + omega * delta;
        let new_pos = target + exp * (delta + temp * dt);
        let new_vel = exp * (vel - omega * temp * dt);
        (new_pos, new_vel)
    }

    #[inline]
    fn step(&mut self, target: [f32; 2], dt: f32) {
        let omega = self.omega.max(1.0);
        let (nx, nvx) = Self::step_axis(self.pos[0], self.vel[0], target[0], omega, dt);
        let (ny, nvy) = Self::step_axis(self.pos[1], self.vel[1], target[1], omega, dt);
        self.pos = [nx, ny];
        self.vel = [nvx, nvy];
    }

    #[inline]
    fn is_settled(&self, target: [f32; 2]) -> bool {
        let dx = (self.pos[0] - target[0]).abs();
        let dy = (self.pos[1] - target[1]).abs();
        let vx = self.vel[0].abs();
        let vy = self.vel[1].abs();
        dx < SETTLE_POS_EPS_PX
            && dy < SETTLE_POS_EPS_PX
            && vx < SETTLE_VEL_EPS_PX_PER_SEC
            && vy < SETTLE_VEL_EPS_PX_PER_SEC
    }
}

/// Stateful per-surface cursor spring animator.
pub struct CursorAnimator {
    config: CursorAnimConfig,
    /// Primary 4-corner springs (`TL, TR, BR, BL`).
    corners: [CornerSpring; 4],
    /// Fast uniform leading-head springs used by [`CursorAnimStyle::Comet`].
    head_corners: [CornerSpring; 4],
    target: Option<CursorTarget>,
    visible: bool,
    initialized: bool,
    animating: bool,
    last_step: Option<Instant>,
    hidden_since: Option<Instant>,
    last_ctx: Option<CursorAnimContext>,
}

impl Default for CursorAnimator {
    fn default() -> Self {
        Self::new(CursorAnimConfig::default())
    }
}

impl CursorAnimator {
    pub fn new(config: CursorAnimConfig) -> Self {
        Self {
            config: config.sanitized(),
            corners: [CornerSpring::default(); 4],
            head_corners: [CornerSpring::default(); 4],
            target: None,
            visible: false,
            initialized: false,
            animating: false,
            last_step: None,
            hidden_since: None,
            last_ctx: None,
        }
    }

    #[inline]
    pub fn config(&self) -> CursorAnimConfig {
        self.config
    }

    #[inline]
    pub fn is_enabled(&self) -> bool {
        self.config.is_enabled()
    }

    /// Update animation configuration. Returns `true` if configuration changed.
    pub fn set_config(&mut self, config: CursorAnimConfig) -> bool {
        let sanitized = config.sanitized();
        if self.config == sanitized {
            return false;
        }
        self.config = sanitized;
        if !self.config.is_enabled() {
            self.reset_snap();
        }
        true
    }

    /// Returns `true` while an active cursor animation still requires future display frames.
    #[inline]
    pub fn is_animating(&self) -> bool {
        self.config.is_enabled() && self.visible && self.animating
    }

    /// Immediately snap any in-flight animation to rest (used on resize, scroll, font change).
    pub fn reset_snap(&mut self) {
        self.snap_to_target();
        self.initialized = false;
        self.last_step = None;
    }

    fn snap_to_target(&mut self) {
        if let Some(t) = self.target {
            let tc = t.corners();
            for (i, corner) in tc.iter().copied().enumerate() {
                self.corners[i].snap(corner);
                self.head_corners[i].snap(corner);
            }
        }
        self.animating = false;
    }

    /// Notify the animator of the latest resolved target cursor and terminal context.
    ///
    /// Advances any active spring to `now`, updates targets, and triggers or snaps
    /// animation as appropriate.
    pub fn sync_target(
        &mut self,
        target: Option<CursorTarget>,
        ctx: CursorAnimContext,
        now: Instant,
    ) {
        if !self.config.is_enabled() {
            self.target = target;
            self.visible = target.is_some();
            self.last_ctx = Some(ctx);
            self.snap_to_target();
            self.initialized = target.is_some();
            self.last_step = Some(now);
            return;
        }

        // First advance any existing in-flight animation up to `now` so a new
        // target mid-flight starts smoothly from the current animated position.
        if self.animating
            && self.visible
            && let Some(prev) = self.last_step
        {
            let dt = now.saturating_duration_since(prev).as_secs_f32();
            if dt > 0.0 {
                self.step_dt(dt);
            }
        }
        self.last_step = Some(now);

        let context_discontinuous = self.last_ctx.is_some_and(|prev| {
            prev.screen != ctx.screen
                || prev.scroll_above_bottom != ctx.scroll_above_bottom
                || (prev.cell_width_px - ctx.cell_width_px).abs() > 0.01
                || (prev.cell_height_px - ctx.cell_height_px).abs() > 0.01
                || (prev.padding_px.0 - ctx.padding_px.0).abs() > 0.01
                || (prev.padding_px.1 - ctx.padding_px.1).abs() > 0.01
        });
        self.last_ctx = Some(ctx);

        let Some(new_target) = target else {
            // Cursor hidden or scrolled out of viewport. Remember when it hid so
            // brief DECTCEM redraw flickers can still animate smoothly.
            if self.visible {
                self.visible = false;
                self.hidden_since = Some(now);
            }
            if context_discontinuous {
                self.initialized = false;
                self.target = None;
            }
            self.animating = false;
            return;
        };

        let hidden_too_long = self
            .hidden_since
            .is_some_and(|t0| now.saturating_duration_since(t0) > HIDDEN_GRACE_WINDOW);
        self.hidden_since = None;
        self.visible = true;

        // Unfocused panes snap immediately to avoid spinning 120Hz in background splits.
        if !ctx.focused || !self.initialized || context_discontinuous || hidden_too_long {
            self.target = Some(new_target);
            self.initialized = true;
            self.snap_to_target();
            return;
        }

        let prev_target = self.target;
        self.target = Some(new_target);

        let Some(prev_t) = prev_target else {
            self.snap_to_target();
            return;
        };

        // Check if cursor pixel geometry actually changed.
        let geom_changed = (prev_t.x - new_target.x).abs() > 0.01
            || (prev_t.y - new_target.y).abs() > 0.01
            || (prev_t.w - new_target.w).abs() > 0.01
            || (prev_t.h - new_target.h).abs() > 0.01;

        if !geom_changed {
            // If cursor hid mid-flight and reappeared within the grace window
            // at the same target cell, snap corners so BlockHollow/next moves
            // don't use stale mid-flight coordinates.
            if !self.animating {
                self.snap_to_target();
            }
            return;
        }

        let cell_dist = prev_t.col.abs_diff(new_target.col) + prev_t.row.abs_diff(new_target.row);

        // When `animate_typing` is off, 1-cell moves (same style) snap immediately.
        let shape_changed = prev_t.style != new_target.style
            || (prev_t.w - new_target.w).abs() > 0.5
            || (prev_t.h - new_target.h).abs() > 0.5;
        if !self.config.animate_typing && cell_dist <= 1 && !shape_changed {
            self.snap_to_target();
            return;
        }

        // Configure spring frequencies for the new displacement.
        self.configure_frequencies(new_target, cell_dist);
        self.animating = true;
    }

    /// Advance the spring to `now` on an animation-only tick.
    /// Returns `true` if visual cursor geometry advanced.
    pub fn advance(&mut self, now: Instant) -> bool {
        if !self.is_animating() {
            return false;
        }
        let dt = match self.last_step {
            Some(prev) => now.saturating_duration_since(prev).as_secs_f32(),
            None => 0.0,
        };
        self.last_step = Some(now);
        if dt <= 0.0 {
            return false;
        }
        self.step_dt(dt);
        true
    }

    /// Deterministic fixed-timestep integration (also used directly by unit tests).
    pub fn step_dt(&mut self, dt_secs: f32) {
        if !self.animating {
            return;
        }
        let Some(target) = self.target else {
            self.animating = false;
            return;
        };
        let dt = dt_secs.clamp(0.0, MAX_STEP_DT_SECS);
        if dt <= 0.0 {
            return;
        }

        let tc = target.corners();
        let mut all_settled = true;
        for (spring, &corner) in self.corners.iter_mut().zip(&tc) {
            spring.step(corner, dt);
            if !spring.is_settled(corner) {
                all_settled = false;
            }
        }
        if self.config.style == CursorAnimStyle::Comet {
            for (spring, &corner) in self.head_corners.iter_mut().zip(&tc) {
                spring.step(corner, dt);
                if !spring.is_settled(corner) {
                    all_settled = false;
                }
            }
        } else {
            self.head_corners = self.corners;
        }

        if all_settled {
            self.snap_to_target();
        }
    }

    fn configure_frequencies(&mut self, target: CursorTarget, cell_dist: u16) {
        let base_duration_secs = (self.config.duration_ms / 1000.0).max(0.01);
        let eff_duration = if cell_dist <= 1 {
            base_duration_secs * TYPING_DURATION_SCALE
        } else {
            base_duration_secs
        };
        let omega_base = SETTLE_OMEGA_FACTOR / eff_duration;

        match self.config.style {
            CursorAnimStyle::Off | CursorAnimStyle::Glide => {
                for i in 0..4 {
                    self.corners[i].omega = omega_base;
                    self.head_corners[i].omega = omega_base;
                }
            }
            CursorAnimStyle::Smear | CursorAnimStyle::Comet => {
                let cur_center = self.current_center();
                let tgt_center = target.center();
                let dx = tgt_center[0] - cur_center[0];
                let dy = tgt_center[1] - cur_center[1];
                let dist = (dx * dx + dy * dy).sqrt();

                // Scale directional stretch smoothly down for tiny 1-cell moves
                // so normal typing glides cleanly without excessive stretch.
                let dist_factor = if cell_dist <= 1 { 0.35 } else { 1.0 };
                let stretch = self.config.trail_length * dist_factor;
                let omega_trail = omega_base;
                let omega_lead = omega_base * (1.0 + 2.2 * stretch);

                if dist < 1e-3 || stretch < 1e-3 {
                    for i in 0..4 {
                        self.corners[i].omega = omega_base;
                        self.head_corners[i].omega = omega_lead;
                    }
                    return;
                }

                let dir = [dx / dist, dy / dist];
                // Unit diagonal vectors from rect center to each corner (`TL, TR, BR, BL`).
                const INV_SQRT2: f32 = std::f32::consts::FRAC_1_SQRT_2;
                const CORNER_DIRS: [[f32; 2]; 4] = [
                    [-INV_SQRT2, -INV_SQRT2], // TL
                    [INV_SQRT2, -INV_SQRT2],  // TR
                    [INV_SQRT2, INV_SQRT2],   // BR
                    [-INV_SQRT2, INV_SQRT2],  // BL
                ];

                for (i, corner_dir) in CORNER_DIRS.iter().enumerate() {
                    // Alignment in [-1, 1]: +1 = leading edge, -1 = trailing edge.
                    let align = corner_dir[0] * dir[0] + corner_dir[1] * dir[1];
                    let t = (0.5 + 0.5 * align).clamp(0.0, 1.0);
                    self.corners[i].omega = omega_trail + (omega_lead - omega_trail) * t;
                    // Comet head always glides uniformly at the fast leading frequency.
                    self.head_corners[i].omega = omega_lead;
                }
            }
        }
    }

    #[inline]
    fn current_center(&self) -> [f32; 2] {
        let cx = 0.25
            * (self.corners[0].pos[0]
                + self.corners[1].pos[0]
                + self.corners[2].pos[0]
                + self.corners[3].pos[0]);
        let cy = 0.25
            * (self.corners[0].pos[1]
                + self.corners[1].pos[1]
                + self.corners[2].pos[1]
                + self.corners[3].pos[1]);
        [cx, cy]
    }

    /// Returns `true` when the block cursor is close enough to its target cell
    /// that the cell's foreground glyph should be inverted to `default_bg`.
    pub fn target_cell_covered(&self) -> bool {
        if !self.visible {
            return false;
        }
        let Some(target) = self.target else {
            return false;
        };
        if !self.animating {
            return true;
        }
        let cw = self
            .last_ctx
            .map_or(target.w.max(1.0), |c| c.cell_width_px.max(1.0));
        let ch = self
            .last_ctx
            .map_or(target.h.max(1.0), |c| c.cell_height_px.max(1.0));
        let cur = if self.config.style == CursorAnimStyle::Comet {
            let hx = 0.25
                * (self.head_corners[0].pos[0]
                    + self.head_corners[1].pos[0]
                    + self.head_corners[2].pos[0]
                    + self.head_corners[3].pos[0]);
            let hy = 0.25
                * (self.head_corners[0].pos[1]
                    + self.head_corners[1].pos[1]
                    + self.head_corners[2].pos[1]
                    + self.head_corners[3].pos[1]);
            [hx, hy]
        } else {
            self.current_center()
        };
        let tgt = target.center();
        let nx = (cur[0] - tgt[0]) / cw;
        let ny = (cur[1] - tgt[1]) / ch;
        (nx * nx + ny * ny) <= 0.55 * 0.55
    }

    /// Current animated corners (`TL, TR, BR, BL`) in physical pixels, or `None` when hidden.
    pub fn current_corners(&self) -> Option<[[f32; 2]; 4]> {
        if !self.visible || self.target.is_none() {
            return None;
        }
        Some([
            self.corners[0].pos,
            self.corners[1].pos,
            self.corners[2].pos,
            self.corners[3].pos,
        ])
    }

    /// Emit GPU cursor quads for the current animated state into `out`.
    pub fn emit_quads(&self, out: &mut Vec<CursorQuadInstance>) {
        out.clear();
        if !self.visible {
            return;
        }
        let Some(target) = self.target else {
            return;
        };

        let stroke = self.last_ctx.map_or(2.0, |c| c.stroke_px.max(1.0));

        if target.style == RenderCursorStyle::BlockHollow {
            let (min_x, min_y, max_x, max_y) = corners_aabb(&self.corners);
            let w = (max_x - min_x).max(0.0);
            let h = (max_y - min_y).max(0.0);
            if w > 0.0 && h > 0.0 {
                out.push(CursorQuadInstance::from_rect(
                    min_x,
                    min_y,
                    w,
                    stroke,
                    target.color,
                ));
                out.push(CursorQuadInstance::from_rect(
                    min_x,
                    min_y + h - stroke,
                    w,
                    stroke,
                    target.color,
                ));
                out.push(CursorQuadInstance::from_rect(
                    min_x,
                    min_y,
                    stroke,
                    h,
                    target.color,
                ));
                out.push(CursorQuadInstance::from_rect(
                    min_x + w - stroke,
                    min_y,
                    stroke,
                    h,
                    target.color,
                ));
            }
            return;
        }

        if !self.animating {
            out.push(CursorQuadInstance::from_rect(
                target.x,
                target.y,
                target.w,
                target.h,
                target.color,
            ));
            return;
        }

        match self.config.style {
            CursorAnimStyle::Off => {
                out.push(CursorQuadInstance::from_rect(
                    target.x,
                    target.y,
                    target.w,
                    target.h,
                    target.color,
                ));
            }
            CursorAnimStyle::Glide => {
                let (min_x, min_y, max_x, max_y) = corners_aabb(&self.corners);
                out.push(CursorQuadInstance::from_rect(
                    min_x,
                    min_y,
                    (max_x - min_x).max(1.0),
                    (max_y - min_y).max(1.0),
                    target.color,
                ));
            }
            CursorAnimStyle::Smear => {
                let quad = [
                    self.corners[0].pos,
                    self.corners[1].pos,
                    self.corners[2].pos,
                    self.corners[3].pos,
                ];
                out.push(CursorQuadInstance::from_corners(quad, target.color));
            }
            CursorAnimStyle::Comet => {
                let trail_quad = [
                    self.corners[0].pos,
                    self.corners[1].pos,
                    self.corners[2].pos,
                    self.corners[3].pos,
                ];
                let head_quad = [
                    self.head_corners[0].pos,
                    self.head_corners[1].pos,
                    self.head_corners[2].pos,
                    self.head_corners[3].pos,
                ];

                // Compute max corner separation between trail and head to fade
                // the comet wake smoothly to 0 as it catches up to the head.
                let mut max_sep = 0.0f32;
                for i in 0..4 {
                    let dx = trail_quad[i][0] - head_quad[i][0];
                    let dy = trail_quad[i][1] - head_quad[i][1];
                    max_sep = max_sep.max((dx * dx + dy * dy).sqrt());
                }
                let cw = self.last_ctx.map_or(16.0, |c| c.cell_width_px.max(1.0));
                let fade = (max_sep / (cw * 0.5)).clamp(0.0, 1.0);
                if fade > 0.02 {
                    let mut trail_color = target.color;
                    trail_color[3] *= COMET_TRAIL_ALPHA * fade;
                    out.push(CursorQuadInstance::from_corners(trail_quad, trail_color));
                }
                out.push(CursorQuadInstance::from_corners(head_quad, target.color));
            }
        }
    }
}

#[inline]
fn rect_corners(x: f32, y: f32, w: f32, h: f32) -> [[f32; 2]; 4] {
    [[x, y], [x + w, y], [x + w, y + h], [x, y + h]]
}

#[inline]
fn corners_aabb(corners: &[CornerSpring; 4]) -> (f32, f32, f32, f32) {
    let mut min_x = corners[0].pos[0];
    let mut max_x = corners[0].pos[0];
    let mut min_y = corners[0].pos[1];
    let mut max_y = corners[0].pos[1];
    for c in &corners[1..] {
        min_x = min_x.min(c.pos[0]);
        max_x = max_x.max(c.pos[0]);
        min_y = min_y.min(c.pos[1]);
        max_y = max_y.max(c.pos[1]);
    }
    (min_x, min_y, max_x, max_y)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ctx(focused: bool) -> CursorAnimContext {
        CursorAnimContext {
            screen: ScreenId::Primary,
            scroll_above_bottom: 0,
            focused,
            cell_width_px: 16.0,
            cell_height_px: 32.0,
            padding_px: (16.0, 16.0),
            stroke_px: 2.0,
        }
    }

    fn block_target(col: u16, row: u16) -> CursorTarget {
        CursorTarget {
            col,
            row,
            x: 16.0 + f32::from(col) * 16.0,
            y: 16.0 + f32::from(row) * 32.0,
            w: 16.0,
            h: 32.0,
            style: RenderCursorStyle::Block,
            color: [0.1, 0.8, 0.3, 1.0],
        }
    }

    /// Check that a 4-corner quad in Y-down screen space is strictly convex
    /// (every consecutive edge cross product has the same sign >= 0).
    fn assert_convex_cw(q: &CursorQuadInstance) {
        let pts = [q.p0, q.p1, q.p2, q.p3];
        for i in 0..4 {
            let a = pts[i];
            let b = pts[(i + 1) % 4];
            let c = pts[(i + 2) % 4];
            let ab = [b[0] - a[0], b[1] - a[1]];
            let bc = [c[0] - b[0], c[1] - b[1]];
            let cross = ab[0] * bc[1] - ab[1] * bc[0];
            assert!(
                cross >= -1e-2,
                "quad corner {i} is non-convex (cross={cross}): {pts:?}"
            );
        }
    }

    #[test]
    fn first_appearance_snaps_without_animating() {
        let mut anim = CursorAnimator::new(CursorAnimConfig {
            style: CursorAnimStyle::Glide,
            ..Default::default()
        });
        let t0 = Instant::now();
        anim.sync_target(Some(block_target(10, 4)), ctx(true), t0);
        assert!(!anim.is_animating());
        let c = anim.current_corners().unwrap();
        assert_eq!(c[0], [176.0, 144.0]);
    }

    #[test]
    fn glide_animates_option_backspace_and_settles_without_overshoot() {
        let mut anim = CursorAnimator::new(CursorAnimConfig {
            style: CursorAnimStyle::Glide,
            duration_ms: 100.0,
            trail_length: 0.55,
            animate_typing: true,
        });
        let t0 = Instant::now();
        // Start at col 20, then Option+Backspace jumps left to col 8.
        anim.sync_target(Some(block_target(20, 0)), ctx(true), t0);
        anim.sync_target(
            Some(block_target(8, 0)),
            ctx(true),
            t0 + Duration::from_millis(10),
        );
        assert!(anim.is_animating());

        let target_x = block_target(8, 0).x;
        let start_x = block_target(20, 0).x;
        let mut prev_x = start_x;
        let mut frames = 0;

        while anim.is_animating() && frames < 120 {
            anim.step_dt(1.0 / 120.0);
            frames += 1;
            let x = anim.current_corners().unwrap()[0][0];
            assert!(
                x >= target_x - 0.5 && x <= prev_x + 0.5,
                "glide should move monotonically left without overshoot: x={x}, prev={prev_x}, target={target_x}"
            );
            prev_x = x;
        }

        assert!(
            !anim.is_animating(),
            "glide failed to settle within 120 frames"
        );
        assert!(
            (5..=30).contains(&frames),
            "unexpected settle frames: {frames}"
        );
        assert_eq!(anim.current_corners().unwrap()[0][0], target_x);
    }

    #[test]
    fn smear_stretches_leading_edge_ahead_of_trailing_edge_and_stays_convex() {
        let mut anim = CursorAnimator::new(CursorAnimConfig {
            style: CursorAnimStyle::Smear,
            duration_ms: 100.0,
            trail_length: 0.75,
            animate_typing: true,
        });
        let t0 = Instant::now();
        // Diagonal jump: col 2, row 1 -> col 18, row 6.
        anim.sync_target(Some(block_target(2, 1)), ctx(true), t0);
        anim.sync_target(
            Some(block_target(18, 6)),
            ctx(true),
            t0 + Duration::from_millis(8),
        );
        assert!(anim.is_animating());

        let mut quads = Vec::new();
        let mut saw_stretch = false;
        for _ in 0..40 {
            anim.step_dt(1.0 / 120.0);
            anim.emit_quads(&mut quads);
            assert_eq!(quads.len(), 1);
            assert_convex_cw(&quads[0]);
            let width = quads[0].p1[0] - quads[0].p0[0];
            if width > 18.0 {
                saw_stretch = true;
            }
            if !anim.is_animating() {
                break;
            }
        }
        assert!(saw_stretch, "expected smear quad to stretch during jump");
        assert!(!anim.is_animating());
    }

    #[test]
    fn comet_emits_trail_and_head_while_moving_and_single_quad_when_settled() {
        let mut anim = CursorAnimator::new(CursorAnimConfig {
            style: CursorAnimStyle::Comet,
            duration_ms: 100.0,
            trail_length: 0.7,
            animate_typing: true,
        });
        let t0 = Instant::now();
        anim.sync_target(Some(block_target(2, 0)), ctx(true), t0);
        anim.sync_target(
            Some(block_target(15, 0)),
            ctx(true),
            t0 + Duration::from_millis(8),
        );

        anim.step_dt(0.016);
        let mut quads = Vec::new();
        anim.emit_quads(&mut quads);
        assert_eq!(quads.len(), 2, "comet should emit trail + head mid-flight");
        assert!(
            quads[0].color[3] < quads[1].color[3],
            "trail quad should be more translucent than head"
        );
        assert_convex_cw(&quads[0]);
        assert_convex_cw(&quads[1]);

        for _ in 0..60 {
            anim.step_dt(1.0 / 60.0);
        }
        assert!(!anim.is_animating());
        anim.emit_quads(&mut quads);
        assert_eq!(
            quads.len(),
            1,
            "settled comet should emit single crisp quad"
        );
    }

    #[test]
    fn animate_typing_false_snaps_single_cell_but_animates_jumps() {
        let mut anim = CursorAnimator::new(CursorAnimConfig {
            style: CursorAnimStyle::Glide,
            duration_ms: 100.0,
            trail_length: 0.55,
            animate_typing: false,
        });
        let t0 = Instant::now();
        anim.sync_target(Some(block_target(5, 0)), ctx(true), t0);
        // 1-cell typing move snaps immediately.
        anim.sync_target(
            Some(block_target(6, 0)),
            ctx(true),
            t0 + Duration::from_millis(16),
        );
        assert!(!anim.is_animating());

        // Multi-cell word jump animates smoothly.
        anim.sync_target(
            Some(block_target(14, 0)),
            ctx(true),
            t0 + Duration::from_millis(32),
        );
        assert!(anim.is_animating());
    }

    #[test]
    fn brief_dectcem_hide_preserves_animation_while_long_hide_snaps() {
        let mut anim = CursorAnimator::new(CursorAnimConfig {
            style: CursorAnimStyle::Glide,
            duration_ms: 100.0,
            trail_length: 0.55,
            animate_typing: true,
        });
        let t0 = Instant::now();
        anim.sync_target(Some(block_target(12, 0)), ctx(true), t0);
        // Brief 10ms hide during shell redraw -> still animates!
        anim.sync_target(None, ctx(true), t0 + Duration::from_millis(5));
        anim.sync_target(
            Some(block_target(4, 0)),
            ctx(true),
            t0 + Duration::from_millis(15),
        );
        assert!(anim.is_animating());

        // Settle, then hide for 300ms (> 200ms grace window) -> snaps on reappear.
        for _ in 0..40 {
            anim.step_dt(0.016);
        }
        let t1 = t0 + Duration::from_millis(100);
        anim.sync_target(None, ctx(true), t1);
        anim.sync_target(
            Some(block_target(20, 5)),
            ctx(true),
            t1 + Duration::from_millis(300),
        );
        assert!(!anim.is_animating());
    }

    #[test]
    fn alt_screen_unfocused_and_scroll_snap_immediately() {
        let mut anim = CursorAnimator::new(CursorAnimConfig {
            style: CursorAnimStyle::Smear,
            duration_ms: 100.0,
            trail_length: 0.55,
            animate_typing: true,
        });
        let t0 = Instant::now();
        anim.sync_target(Some(block_target(10, 10)), ctx(true), t0);

        // Alternate screen switch snaps.
        let mut alt_ctx = ctx(true);
        alt_ctx.screen = ScreenId::Alternate;
        anim.sync_target(
            Some(block_target(0, 0)),
            alt_ctx,
            t0 + Duration::from_millis(16),
        );
        assert!(!anim.is_animating());

        // Unfocused pane snaps.
        anim.sync_target(
            Some(block_target(12, 0)),
            ctx(false),
            t0 + Duration::from_millis(32),
        );
        assert!(!anim.is_animating());

        // Scroll offset change snaps.
        anim.sync_target(
            Some(block_target(12, 0)),
            ctx(true),
            t0 + Duration::from_millis(48),
        );
        let mut scrolled_ctx = ctx(true);
        scrolled_ctx.scroll_above_bottom = 5;
        anim.sync_target(
            Some(block_target(12, 5)),
            scrolled_ctx,
            t0 + Duration::from_millis(64),
        );
        assert!(!anim.is_animating());
    }

    #[test]
    fn target_cell_covered_waits_until_cursor_approaches_target() {
        let mut anim = CursorAnimator::new(CursorAnimConfig {
            style: CursorAnimStyle::Glide,
            duration_ms: 100.0,
            trail_length: 0.55,
            animate_typing: true,
        });
        let t0 = Instant::now();
        anim.sync_target(Some(block_target(20, 0)), ctx(true), t0);
        assert!(anim.target_cell_covered());

        anim.sync_target(
            Some(block_target(2, 0)),
            ctx(true),
            t0 + Duration::from_millis(8),
        );
        assert!(
            !anim.target_cell_covered(),
            "distant target cell should not invert before block arrives"
        );

        for _ in 0..40 {
            anim.step_dt(0.016);
        }
        assert!(anim.target_cell_covered());
    }
}
