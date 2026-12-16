// WGSL shaders for nd7-render: instanced rectangles + dual-atlas (mask + color) glyphs.

struct Globals {
    viewport_size: vec2<f32>,
    _pad: vec2<f32>,
};

@group(0) @binding(0)
var<uniform> globals: Globals;

fn px_to_ndc(px: vec2<f32>) -> vec4<f32> {
    let ndc = vec2<f32>(
        (px.x / globals.viewport_size.x) * 2.0 - 1.0,
        1.0 - (px.y / globals.viewport_size.y) * 2.0,
    );
    return vec4<f32>(ndc, 0.0, 1.0);
}

fn quad_corner(vertex_index: u32) -> vec2<f32> {
    switch vertex_index {
        case 0u: { return vec2<f32>(0.0, 0.0); }
        case 1u: { return vec2<f32>(1.0, 0.0); }
        case 2u: { return vec2<f32>(0.0, 1.0); }
        case 3u: { return vec2<f32>(1.0, 0.0); }
        case 4u: { return vec2<f32>(1.0, 1.0); }
        default: { return vec2<f32>(0.0, 1.0); }
    }
}

// ---------------------------------------------------------------------------
// Pass 1: Colored rectangles (cell backgrounds, selection, decorations, cursor)
// ---------------------------------------------------------------------------

struct RectIn {
    @location(0) pos: vec2<f32>,
    @location(1) size: vec2<f32>,
    @location(2) color: vec4<f32>,
};

struct RectOut {
    @builtin(position) clip_pos: vec4<f32>,
    @location(0) color: vec4<f32>,
};

@vertex
fn vs_rect(@builtin(vertex_index) vid: u32, inst: RectIn) -> RectOut {
    let corner = quad_corner(vid);
    let px = inst.pos + corner * inst.size;
    var out: RectOut;
    out.clip_pos = px_to_ndc(px);
    out.color = inst.color;
    return out;
}

@fragment
fn fs_rect(in: RectOut) -> @location(0) vec4<f32> {
    return vec4<f32>(in.color.rgb * in.color.a, in.color.a);
}

// ---------------------------------------------------------------------------
// Pass 1b: Smooth animated cursor / smear / comet convex quads (anti-aliased)
// ---------------------------------------------------------------------------

struct CursorIn {
    @location(0) p0: vec2<f32>,
    @location(1) p1: vec2<f32>,
    @location(2) p2: vec2<f32>,
    @location(3) p3: vec2<f32>,
    @location(4) color: vec4<f32>,
};

struct CursorOut {
    @builtin(position) clip_pos: vec4<f32>,
    @location(0) px_pos: vec2<f32>,
    @location(1) @interpolate(flat) p0: vec2<f32>,
    @location(2) @interpolate(flat) p1: vec2<f32>,
    @location(3) @interpolate(flat) p2: vec2<f32>,
    @location(4) @interpolate(flat) p3: vec2<f32>,
    @location(5) @interpolate(flat) color: vec4<f32>,
};

@vertex
fn vs_cursor(@builtin(vertex_index) vid: u32, inst: CursorIn) -> CursorOut {
    let min_xy = min(min(inst.p0, inst.p1), min(inst.p2, inst.p3)) - vec2<f32>(1.0, 1.0);
    let max_xy = max(max(inst.p0, inst.p1), max(inst.p2, inst.p3)) + vec2<f32>(1.0, 1.0);
    let corner = quad_corner(vid);
    let px = mix(min_xy, max_xy, corner);
    var out: CursorOut;
    out.clip_pos = px_to_ndc(px);
    out.px_pos = px;
    out.p0 = inst.p0;
    out.p1 = inst.p1;
    out.p2 = inst.p2;
    out.p3 = inst.p3;
    out.color = inst.color;
    return out;
}

fn cursor_edge_sdf(q: vec2<f32>, a: vec2<f32>, b: vec2<f32>) -> f32 {
    let e = b - a;
    let len = length(e);
    if len < 1e-4 {
        return -1e6;
    }
    // Outward normal for CW winding in Y-down screen coordinates (TL -> TR -> BR -> BL).
    let n = vec2<f32>(e.y, -e.x) / len;
    return dot(q - a, n);
}

@fragment
fn fs_cursor(in: CursorOut) -> @location(0) vec4<f32> {
    let e01 = in.p1 - in.p0;
    let e02 = in.p2 - in.p0;
    let e03 = in.p3 - in.p0;
    let area2 = (e01.x * e02.y - e01.y * e02.x) + (e02.x * e03.y - e02.y * e03.x);
    if area2 <= 1e-3 {
        return vec4<f32>(0.0, 0.0, 0.0, 0.0);
    }

    let d0 = cursor_edge_sdf(in.px_pos, in.p0, in.p1);
    let d1 = cursor_edge_sdf(in.px_pos, in.p1, in.p2);
    let d2 = cursor_edge_sdf(in.px_pos, in.p2, in.p3);
    let d3 = cursor_edge_sdf(in.px_pos, in.p3, in.p0);
    let sdf = max(max(d0, d1), max(d2, d3));
    let coverage = clamp(0.5 - sdf, 0.0, 1.0);
    let a = in.color.a * coverage;
    return vec4<f32>(in.color.rgb * a, a);
}

// ---------------------------------------------------------------------------
// Pass 2: Glyphs (monochrome R8 alpha mask + RGBA color emoji)
// ---------------------------------------------------------------------------

@group(1) @binding(0)
var mask_tex: texture_2d<f32>;

@group(1) @binding(1)
var color_tex: texture_2d<f32>;

@group(1) @binding(2)
var atlas_sampler: sampler;

struct GlyphIn {
    @location(0) pos: vec2<f32>,
    @location(1) size: vec2<f32>,
    @location(2) uv_min: vec2<f32>,
    @location(3) uv_max: vec2<f32>,
    @location(4) color: vec4<f32>,
    @location(5) kind: u32,
};

struct GlyphOut {
    @builtin(position) clip_pos: vec4<f32>,
    @location(0) uv: vec2<f32>,
    @location(1) color: vec4<f32>,
    @location(2) @interpolate(flat) kind: u32,
};

@vertex
fn vs_glyph(@builtin(vertex_index) vid: u32, inst: GlyphIn) -> GlyphOut {
    let corner = quad_corner(vid);
    let px = inst.pos + corner * inst.size;
    let uv = mix(inst.uv_min, inst.uv_max, corner);
    var out: GlyphOut;
    out.clip_pos = px_to_ndc(px);
    out.uv = uv;
    out.color = inst.color;
    out.kind = inst.kind;
    return out;
}

@fragment
fn fs_glyph(in: GlyphOut) -> @location(0) vec4<f32> {
    if in.kind == 1u {
        let texel = textureSample(color_tex, atlas_sampler, in.uv);
        let a = texel.a * in.color.a;
        return vec4<f32>(texel.rgb * a, a);
    }
    let alpha = textureSample(mask_tex, atlas_sampler, in.uv).r;
    let a = in.color.a * alpha;
    return vec4<f32>(in.color.rgb * a, a);
}
