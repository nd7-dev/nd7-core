# nd7-render Design (and where libnd7term went)

Status: **accepted direction** ([ADR-0009](../DECISIONS.md) and [ADR-0010](../DECISIONS.md), 2026-12-12); `nd7-render` details below are **proposed** and will be refined by spike S2.

## `libnd7term` (moved)

`libnd7term` (Cargo package `nd7term`) lives in its own repository at `~/code/nd7/libnd7term` (next to `nd7-core`), with no remote configured yet ([ADR-0010](../DECISIONS.md)). Its design, milestone plan, and decision log live in that repository under `docs/DESIGN.md`, `docs/PLAN.md`, and `docs/DECISIONS.md`.

In brief:
- Headless VT terminal core in Rust (no I/O, threads, clock, or global state; `#![forbid(unsafe_code)]`).
- Shared by `nd7d` (`block.capture`, `0x04` attach snapshots) and `nd7-render` (client terminal replica).
- Modelled on Ghostty's terminal architecture with MIT attribution where code or tables are translated, and no `libghostty` or Zig dependency.

## Sibling crate: `nd7-render` (proposed)

Lives at `crates/nd7-render` in the proposed workspace. Used by clients only; never linked into `nd7d`.

- **Scope:**
  - GPU renderer (Metal on macOS first; portable path for future Linux clients).
  - Font stack: font discovery, shaping, fallback, colour emoji, ligatures, and glyph atlas.
  - Cursor and selection rendering.
- **C ABI surface** (consumed by `apps/macos/`):
  - Create surface bound to a `CAMetalLayer`.
  - Feed terminal bytes into the embedded `libnd7term` instance.
  - Deliver key, mouse, and resize events in; receive encoded terminal bytes out via callback.
  - Selection queries and copy helpers.
  - Emit clipboard, link, and notification events out to the Swift shell.
  - C header generated via `cbindgen`; packaged by `cargo` as a universal (`arm64` + `x86_64`) xcframework.
- **Open technical choices (spike S2):**
  - `wgpu` vs. the `metal` crate directly.
  - CoreText on macOS vs. a portable shaper (`swash` / `cosmic-text` / HarfBuzz) reusable on Linux.
- **Stopgap:** if `nd7-render` lags behind F5, the Swift shell may render `libnd7term` cells with CoreText first and switch the view over to `nd7-render` once ready.
