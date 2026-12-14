# Spike S2: Swift/AppKit ↔ Rust GPU Rendering (`nd7-render` on `libnd7term`)

2026-12-14. Apple M1 Pro, macOS 27.2.1 (26B131), Xcode 27.2 / Swift 6.4.2, Rust 1.100.0-nightly, `libnd7term` at `7e4fa6b`, `wgpu` 24.0.5, `swash` 0.2.10, `fontdb` 0.23.0, `cbindgen` 0.28.0.

## Headline

The Swift/AppKit ↔ `nd7-render` (`wgpu` on `CAMetalLayer` + `swash`/`fontdb` + `libnd7term`) stack is proven end to end and beats the F5 latency budget by an order of magnitude:

- **Keystroke-to-present latency (200 real `CAMetalLayer` + PTY round-trips):** **p50 = 0.455 ms**, p95 = 1.688 ms, p99 = 5.493 ms (target: p50 < 10 ms).
- **Frame time on Metal (release, 2× Retina):** 80×24 full 256-color SGR builds in **90 µs** CPU + **1.54 ms** GPU wait; a packed 200×62 (12,400-cell) truecolor grid builds in **489 µs** CPU + **2.05 ms** total (~480 FPS).
- **Idle clean-frame check:** **15.9 ns/call** via `nd7term::RenderState` O(1) dirty tracking.
- **Startup and RSS:** **182.7 ms** warm (464 ms cold Metal PSO compile) and **75.4 MB** RSS after replacing eager font reads with lazy `mmap` fallback loading (down from 1,418 ms / 324.6 MB).
- **Packaging:** `cargo build` + `cbindgen` + `xcodebuild -create-xcframework` produces `build/Nd7Render.xcframework` (38 MB static archive) and links cleanly into a **7.0 MB** native SwiftPM binary (`apps/macos/.build/release/Nd7Terminal`) with zero Zig or `libghostty` dependencies.

Recommendation: **accept `wgpu` + `swash`/`fontdb` + opaque `cbindgen` C ABI** as the `nd7-render` foundation (recorded in ADR-0011) and proceed to wiring `nd7d` (F1–F5).

## What was built

1. **Cargo workspace (`Cargo.toml` + `crates/nd7-render`):**
   - Root `nd7-core` (`nd7` and `nd7-exec`) remains intact as `default-members = ["."]`; CI and `Makefile` run `fmt`, `clippy`, and `test` on both `nd7-core` and `nd7-render`.
   - `crates/nd7-render` compiles as `["staticlib", "rlib"]` and consumes `nd7term` pinned to `https://github.com/nd7-dev/libnd7term` rev `7e4fa6b`.
   - `build.rs` runs `cbindgen` to emit `crates/nd7-render/include/nd7_render.h` (syntax-checked under `clang -Wall -Wextra -Werror`) and `include/module.modulemap` (`module CNd7Render`).
2. **GPU renderer & portable font stack (`crates/nd7-render/src/`):**
   - `atlas.rs`: dual shelf-packed CPU-backed atlases (`R8Unorm` monochrome mask + `Rgba8UnormSrgb` color emoji), 1 px gutter, dynamic growth from 1024² up to 4096², dirty row-span tracking for incremental `queue.write_texture` uploads.
   - `font.rs`: `fontdb` + `swash` + `memmap2`. Startup loads only primary monospace faces (`SFNSMono` / `Menlo` on macOS, `DejaVu Sans Mono` / `Liberation Mono` on Linux). Emoji (`Apple Color Emoji`, `Noto Color Emoji`), symbols, and CJK fallbacks are `mmap`-ed lazily on the first non-ASCII miss; full system font scan runs only on a further miss or explicit custom family request. Printable ASCII hits a flat `[Option<CachedGlyph>; 96]` per style (`Regular`/`Bold`/`Italic`/`BoldItalic`, with synthetic emboldening when no bold face exists).
   - `scene.rs` + `shader.wgsl`: converts `nd7term::RenderState` into two flat instanced buffers drawn in one render pass (2 draw calls/frame):
     - Pass 1 (`RectInstance`): run-merged non-default backgrounds, selection overlay, single/double/curly/dotted/dashed underlines, strikethrough, overline, and all 4 cursor shapes (`Block`, `Bar`, `Underline`, `BlockHollow`).
     - Pass 2 (`GlyphInstance`): monochrome mask and RGBA color emoji quads with sRGB→linear color conversion.
   - `gpu.rs`: `wgpu` Metal surface attached directly to `CAMetalLayer*` (`SurfaceTargetUnsafe::CoreAnimationLayer`) with `PresentMode::Fifo`, `desired_maximum_frame_latency: 1`, plus an offscreen `Bgra8UnormSrgb` target used by unit tests and benchmarks (gracefully skipped when no GPU adapter exists on headless Linux CI).
   - `surface.rs` + `ffi.rs`: opaque `Nd7Surface` handle covering lifecycle, `feed`, `render`/`render_force`, `resize`, `set_font_size`, `key`/`mouse`/`scroll`/`paste`/`focus`, `selection_text`/`clear_selection`/`select_all`, `stats`, and synchronous policy callbacks (OSC 52 clipboard reads denied by default).
3. **Packaging & native macOS MVP (`scripts/build-macos-xcframework.sh`, `apps/macos/`):**
   - Builds `libnd7_render.a` (`arm64` host default, `--universal` for `arm64` + `x86_64` via `lipo`) and packages `build/Nd7Render.xcframework`.
   - `apps/macos/` (SwiftPM, `Nd7Terminal`) hosts a `CAMetalLayer`-backed `NSView` (`TerminalView`), spawns `/bin/zsh -l` on a local POSIX PTY (`openpty` + `posix_spawn` with `POSIX_SPAWN_SETSID`), forwards keyboard/mouse/scroll/resize/focus/copy/paste/font-zoom events, and ships a `--bench-latency` mode.

## Measurements

### 1. End-to-end `CAMetalLayer` + POSIX PTY benchmark (`Nd7Terminal --bench-latency 200`)

Measured with a live AppKit window (960×600 pt @ 2× Retina = 1920×1200 px) driving `/bin/sh -c "stty raw -echo; exec /bin/cat"` over a real POSIX PTY. Each sample times from `nd7_surface_key` injection → `write(masterFd)` → kernel PTY → child echo → `read(masterFd)` → main queue dispatch → `nd7_surface_feed` → `nd7_surface_render` (`CAMetalLayer` `present()`), spaced 8 ms apart to avoid coalescing:

| Metric | Before lazy `mmap` fonts | After lazy `mmap` fonts (final) | Target |
|---|---:|---:|---|
| Warm startup → first presented frame | 1,417.68 ms (cold) | **182.72 ms** (464 ms cold Metal PSO) | — |
| Resident memory (RSS) | 324.59 MB | **75.36 MB** | — |
| Keystroke-to-present **p50** | 1.718 ms | **0.455 ms** | **< 10 ms** |
| Keystroke-to-present **p95** | 4.323 ms | **1.688 ms** | — |
| Keystroke-to-present **p99** | 8.483 ms | **5.493 ms** | — |
| Keystroke-to-present min / max | 0.497 / 9.705 ms | **0.300 / 7.272 ms** | — |
| CPU `scene.build` p50 | — | **91.0 µs** | — |
| Metal `render` + `present()` p50 / p95 | — | **252.0 / 906.0 µs** | — |

### 2. Rust GPU & font microbenchmarks

Measured with `examples/bench_s2`, the ad-hoc spike bench that `examples/bench` has since replaced, against real Metal offscreen rendering (`wait_idle` synchronized per frame, 200 iterations after 10 warmup frames, 2× Retina `16×32 px` cells):

| Workload | CPU `scene.build` p50 | Metal encode+submit p50 | GPU `wait_idle` p50 | Total p50 (p95) | Primitives |
|---|---:|---:|---:|---:|---|
| `FontEngine::new` (lazy `mmap`) | — | — | — | **2.06 ms** | 4 SF Mono faces |
| `GpuRenderer::new_offscreen` (cold) | — | — | — | **441.50 ms** | Metal device + WGSL→MSL PSO |
| Clean-frame O(1) skip (`render(false)`) | — | — | — | **15.9 ns/call** | 0 |
| 80×24 single-char keystroke | 45.0 µs | 87.4 µs | 1,272.2 µs | **1.40 ms** (1.53 ms) | 1 rect, 226 glyphs |
| 80×24 full 256-color SGR | 90.0 µs | 158.0 µs | 1,284.3 µs | **1.54 ms** (1.75 ms) | 480 rects, 1,920 glyphs |
| First emoji + CJK frame (cold fallback) | — | — | — | **4.29 ms** | lazy `mmap` + rasterize |
| 80×24 cached emoji + CJK + SGR | 74.0 µs | 103.3 µs | 1,270.1 µs | **1.45 ms** (1.59 ms) | 467 rects, 1,901 glyphs |
| 200×62 dense truecolor (~12.4k cells) | 489.0 µs | 271.7 µs | 1,279.4 µs | **2.05 ms** (2.40 ms) | 1 rect, 12,400 glyphs |

### 3. Build artifact sizes (`aarch64-apple-darwin`, release)

| Artifact | Size | Notes |
|---|---:|---|
| `build/macos-lib/libnd7_render.a` | 38 MB | Unstripped Rust staticlib (`wgpu` + `naga` + `swash` + `fontdb` + `nd7term` + `std`) |
| `build/Nd7Render.xcframework` | 38 MB | Single-arch `arm64` xcframework + headers + modulemap |
| `apps/macos/.build/release/Nd7Terminal` | 7.0 MB | Final dead-stripped macOS executable linking `Nd7Render.xcframework` |

## Technical evaluations

### `wgpu` on `CAMetalLayer` vs. direct `metal` crate

- **Performance:** `wgpu` submits 2 instanced draw calls in 87–272 µs CPU and presents at 0.455 ms p50 end to end. At 12,400 dense truecolor cells, total frame time is 2.05 ms (well inside an 8.33 ms 120 Hz ProMotion budget). There is no frame-time reason to drop to direct Metal.
- **Cold startup trade-off:** `wgpu` + Naga WGSL→MSL shader compilation accounts for ~440 ms on cold Metal shader cache misses and ~150 ms warm. Direct `metal` with a build-time precompiled `.metallib` would save ~150–300 ms on cold start and ~15–20 MB of staticlib `.a` size (the linked app binary would drop by ~3–4 MB).
- **Portability:** `wgpu` lets the exact same Rust renderer and WGSL shader target Linux (Vulkan/Wayland/X11) with zero renderer rewrite. Direct `metal` would require a second Vulkan renderer later.
- **Verdict:** **Keep `wgpu`**. Its runtime latency and throughput already crush our targets, and its portability directly serves ADR-0009. If cold-start time becomes user-visible later, enabling `wgpu` pipeline caching or caching compiled MSL is far cheaper than maintaining two GPU backends.

### Portable `swash` + `fontdb` vs. `cosmic-text` vs. CoreText

- **Why `swash` + `fontdb` won over CoreText:** Identical code path on macOS and Linux; no Objective-C bridging for glyph rasterization; Apple Color Emoji (`sbix`), Noto Color Emoji (`CBDT`), and `COLR` all rasterize through `swash::scale::Render` with zero platform-specific raster code.
- **Why direct `swash` + `fontdb` won over `cosmic-text`:** Terminal grids are fixed monospace cells, not multi-paragraph reflowed rich text. Driving `swash` directly gives exact monospace cell metrics, an O(1) ASCII table (0 shaping cost per frame), and full control over lazy `mmap` fallback loading.
- **Critical lesson learned (lazy `mmap` fonts):** Eagerly `std::fs::read`-ing macOS fallback `.ttc` files (`Apple Color Emoji.ttc` ~180 MB, `PingFang.ttc` ~75 MB, `Arial Unicode.ttf` ~23 MB) bloated startup to 1.42 s and RSS to 325 MB. Memory-mapping font files via `memmap2` and loading fallback collections lazily on the first non-ASCII miss cut `FontEngine::new` to **2.06 ms**, RSS to **75.4 MB**, and kept the first cold emoji+CJK frame at **4.29 ms**.

### Swift ↔ Rust C ABI & AppKit integration findings

1. **`cbindgen` enums for Swift:** Rust `#[repr(i32)]` enums emit both `enum Foo { ... };` and `typedef int32_t Foo;`, which causes Swift's Clang importer to fail with ambiguous type lookup. Using `#[repr(C)]` with `[enum] prefix_with_name = true` in `cbindgen.toml` produces unambiguous `typedef enum` definitions that compile cleanly under both `clang -Wall -Wextra -Werror` and Swift 6.
2. **Thread-safe PTY spawning in Swift:** Apple's Darwin Swift overlay marks `fork()` unavailable in multi-threaded GUI apps. `openpty` + `posix_spawn` with `POSIX_SPAWN_SETSID` and `posix_spawn_file_actions_addopen` on the slave PTY path (without `O_NOCTTY`) cleanly assigns a controlling TTY to `/bin/zsh -l` without `fork()` hazards.
3. **Security default verified:** `nd7_surface_feed` routes OSC 52 clipboard writes through the host policy callback and denies OSC 52 clipboard reads by default (`has_clipboard_read() == false`).
4. **Headless Linux CI compatibility:** `nd7_surface_new_metal` is exported on all platforms (returning `NULL` on non-macOS) so `nd7_render.h` is byte-identical on macOS and Linux, and `GpuRenderer::new_offscreen` degrades cleanly when no GPU adapter is present.

## Open follow-ups for F5

- Wire `TerminalView` to `nd7d`'s control and binary data connections (`0x01`/`0x02`/`0x03`/`0x04`) alongside local PTY fallback.
- Implement `NSTextInputClient` on `TerminalView` for full CJK/dead-key IME composition (`composing = true` is already wired in `Nd7KeyEvent`).
- Add multi-cell programming ligature shaping runs across adjacent monospace cells.
- Add `x86_64-apple-darwin` target in macOS release CI for universal `--universal` xcframework builds.
- Note minor `libnd7term` quirk found during testing: `RenderState::begin_update` short-circuits `term.take_colors_dirty()` when `!self.initialized`, so setting default colors before the first frame required clearing `take_colors_dirty()` once in `Surface::from_parts` to avoid a redundant second frame.
