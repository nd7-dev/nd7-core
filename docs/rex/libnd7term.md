# `nd7-render` Architecture & Design (and `libnd7term`)

Status: **accepted and implemented (Spike S2 MVP)** — [ADR-0009](../DECISIONS.md), [ADR-0010](../DECISIONS.md), and [ADR-0011](../DECISIONS.md); benchmarked in [Spike S2](../spikes/2026-12-14-S2-rendering.md) (2026-12-14).

## `libnd7term` (external repository)

`libnd7term` (Cargo package `nd7term`) lives at `https://github.com/nd7-dev/libnd7term` (local checkout `~/code/nd7/libnd7term`, [ADR-0010](../DECISIONS.md)) and is pinned by `nd7-core` at commit `7e4fa6b` (100% non-kitty `libghostty-vt` 1.1.0 parity, 972/972 tests, `#![forbid(unsafe_code)]`, zero runtime dependencies). Its own design, plan, and decision log live in that repository (`docs/DESIGN.md`, `docs/PLAN.md`, `docs/DECISIONS.md`).

`nd7term` is shared by both `crates/nd7-render` (client terminal replica) and the upcoming `nd7d` daemon (`block.capture`, `0x04` attach snapshots).

## `crates/nd7-render` architecture

`crates/nd7-render` compiles as `["staticlib", "rlib"]` for native clients only and is never linked into `nd7d`.

```mermaid
flowchart LR
    Swift["apps/macos/ (Swift/AppKit)<br/>TerminalView (CAMetalLayer)"]
    FFI["ffi.rs<br/>Nd7Surface* C ABI (cbindgen)"]
    Surf["surface.rs<br/>Surface + HostEffects"]
    VT["nd7term<br/>Terminal + RenderState + SelectionGesture"]
    Font["font.rs<br/>swash + fontdb + lazy mmap"]
    Atlas["atlas.rs<br/>R8 mask + RGBA8 color emoji"]
    Scene["scene.rs<br/>RectInstance + GlyphInstance"]
    GPU["gpu.rs + shader.wgsl<br/>wgpu (Metal / Vulkan / Offscreen)"]

    Swift <-->|"nd7_surface_*"| FFI
    FFI --> Surf
    Surf --> VT
    Surf --> Font --> Atlas
    Surf --> Scene --> GPU
    GPU -->|"CAMetalLayer present"| Swift
```

### Module breakdown

| Module | Responsibility |
| --- | --- |
| `src/atlas.rs` | Dual shelf-packed CPU-backed atlases (`R8Unorm` monochrome mask + `Rgba8UnormSrgb` color emoji), 1 px gutter, dynamic growth (`1024²` → `4096²`), dirty row-span tracking for incremental GPU uploads. |
| `src/font.rs` | Portable font discovery (`fontdb`), shaping (`swash::shape`), and rasterization (`swash::scale`) with `memmap2`. Loads only primary monospace faces at startup (~2 ms); emoji (`Apple Color Emoji` `sbix` / `Noto Color Emoji` `CBDT`), symbols, and CJK `.ttc` collections are `mmap`-ed lazily on first non-ASCII miss. Printable ASCII uses an O(1) array cache per style (`Regular`/`Bold`/`Italic`/`BoldItalic` + synthetic embolden). |
| `src/scene.rs` + `src/shader.wgsl` | Consumes `nd7term::RenderState` to emit two instanced buffers per frame: `RectInstance` (run-merged non-default backgrounds, selection overlay, 5 underline styles, strikethrough, overline, and all 4 cursor shapes) and `GlyphInstance` (monochrome mask + color emoji quads with sRGB→linear conversion). |
| `src/gpu.rs` | `wgpu` renderer (`metal` + `wgsl` on macOS attaching directly to `CAMetalLayer*` via `SurfaceTargetUnsafe::CoreAnimationLayer`; Vulkan on Linux; offscreen `Bgra8UnormSrgb` target for tests/benchmarks). Single render pass, 2 instanced draw calls/frame, `PresentMode::Fifo`, `desired_maximum_frame_latency: 1`. |
| `src/surface.rs` | Ties together `Terminal`, `RenderState`, `SelectionGesture`, `MouseEncoder`, `FontEngine`, `GlyphAtlas`, `Scene`, `GpuRenderer`, frame telemetry (`FrameStats`), and policy-checked `Effects` bridging (`HostEffects`). |
| `src/ffi.rs` + `build.rs` | Opaque `Nd7Surface*` C ABI with `#[repr(C)]` enums (`prefix_with_name = true`), generating `include/nd7_render.h` and `include/module.modulemap` (`module CNd7Render`). |

### C ABI contract (`include/nd7_render.h`)

- **Lifecycle:** `nd7_surface_new_metal`, `nd7_surface_new_headless`, `nd7_surface_free`, `nd7_render_version`.
- **Stream & rendering:** `nd7_surface_feed`, `nd7_surface_render` (O(1) clean skip, respects DEC mode 2026 sync output), `nd7_surface_render_force`, `nd7_surface_stats`.
- **Geometry & typography:** `nd7_surface_resize`, `nd7_surface_cell_size`, `nd7_surface_set_font_size`.
- **Input & selection:** `nd7_surface_key`, `nd7_surface_mouse`, `nd7_surface_scroll`, `nd7_surface_paste`, `nd7_surface_focus`, `nd7_surface_selection_text` + `nd7_bytes_free`, `nd7_surface_clear_selection`, `nd7_surface_select_all`.
- **Synchronous host callbacks (`Nd7Callbacks`):** `write_pty`, `title_changed`, `pwd_changed`, `bell`, `desktop_notification`, `clipboard_write` (policy-gated), `clipboard_read` (denied by default), `render_hold`, `progress_report`, `resize_request`.

### Packaging & macOS client (`apps/macos/`)

- `scripts/build-macos-xcframework.sh` compiles `libnd7_render.a` (`arm64` host default, `--universal` for `arm64` + `x86_64`) and packages `build/Nd7Render.xcframework` with headers and modulemap.
- `apps/macos/` (SwiftPM, `Nd7Terminal`) links `CNd7Render` directly as a `.binaryTarget`, hosts a `CAMetalLayer`-backed `NSView` (`TerminalView`), and currently drives a local `/bin/zsh -l` PTY via `openpty` + `posix_spawn` (`POSIX_SPAWN_SETSID`). In F5, `TerminalView` attaches to `nd7d`'s data-plane socket (`0x01`–`0x04`).

### Measured Spike S2 baseline (Apple M1 Pro, 2× Retina)

- **Keystroke-to-present latency (200 real PTY + `CAMetalLayer` samples):** p50 **0.455 ms**, p95 **1.688 ms**, p99 **5.493 ms** (target: p50 < 10 ms).
- **Frame time:** 80×24 full 256-color SGR = **90 µs** CPU / **1.54 ms** total; 200×62 (12,400 cells) truecolor = **489 µs** CPU / **2.05 ms** total; clean skip = **15.9 ns**.
- **Footprint:** **182.7 ms** warm startup (464 ms cold PSO compile), **75.4 MB** RSS, **7.0 MB** linked Swift executable (`38 MB` unstripped `.xcframework`).

### Remaining F5 enhancements

- Connect `TerminalView` to `nd7d` control/data sockets alongside local PTY mode.
- Add `NSTextInputClient` IME composition (`composing` flag is already wired in `Nd7KeyEvent`).
- Add multi-cell programming ligature shaping runs across adjacent monospace cells.
- Add optional `wgpu` pipeline caching if cold Metal PSO compile time needs further reduction.
