# Terminal performance plan

Status: accepted 2026-12-14. Owner of this file: the ND7 orchestrator.

We measure the path one byte takes from the shell to the screen, give each
stage an owner, and let one benchmark gate decide what counts as a win. We
compare against our own numbers only.

## Rules for every round

- **One change per round:** hypothesis, evidence, change, interleaved A/B,
  then kept or reverted. Record reverted rounds too.
- **Correctness first:** golden-image tests and the VT parity tests must stay
  green. A speedup that skips shaping or bidi doesn't count.
- **Benchmark gate:** each repo keeps its baseline as JSON (`bench/baseline.json`)
  and a `make bench` that reruns the suite and fails when any metric is more
  than 5% worse. A kept round updates the baseline in the same commit.
- **One benchmark at a time:** wrap every benchmark run in
  `lockf -k /tmp/nd7-bench.lock <command>` so two workers never measure at
  once. Builds can still run; that is why A/B runs interleave. The
  orchestrator reruns final numbers on a quiet machine before merging.
- **Ledger:** results go in each repo's round log; targets and current
  numbers go in `docs/BENCHMARKS.md`.

## Owners

| Owner | Repo and branch | Scope |
| --- | --- | --- |
| VT worker | `libnd7term`, `perf/round-3` | parse and grid |
| Renderer worker | `nd7-core`, `perf/render-i18n` | `nd7-render`; frame pacing and threading in the terminal view |
| UI worker | `nd7-core`, `feat/macos-ui-shell` | the shell app and its window; merging the two terminal views |
| Orchestrator | all | review, merge to `main`, move `nd7-core`'s `libnd7term` pin |

## Targets

Proposed 2026-12-14, Apple M1 Pro, 120 Hz built-in display.

| Metric | 2026-12-14 | Target |
| --- | ---: | ---: |
| Keystroke to on-screen, p50 | 22 ms | ≤ 12 ms, or the measured macOS floor |
| VT ingest, Arabic with harakat and mixed scripts | 36–70 MiB/s | at least CJK (~1,400 MiB/s) |
| End-to-end scroll, any script | 60–73 MiB/s | ≥ 500 MiB/s |
| 9 panes streaming, typing in a 10th | not measured | no dropped frames in the focused pane |
| Startup to first frame | 258 ms | < 100 ms |
| Memory per extra pane | not measured | < 5 MB |

## Work by stage, in order

### VT worker

1. The four causes found in round 3: the row-wide fallback after one mark,
   the double cluster check, per-mark `HashMap` storage, and no bulk loop for
   2-byte UTF-8.
2. Add `bench/baseline.json` and `make bench` to `libnd7term`.
3. Then profile the remaining presets for whatever is next.

### Renderer worker

1. **Phase 1 first:** shaping, font fallback, emoji sequences, bidi and
   built-in glyphs, until the known-broken golden tests pass. Arabic is a
   must; speed work doesn't jump ahead of it.
2. Add `bench/baseline.json` and `make bench` to `nd7-core`.
3. **Find the latency floor:** test `CAMetalLayer.maximumDrawableCount`,
   `presentsWithTransaction`, `displaySyncEnabled` and wgpu's
   `desired_maximum_frame_latency`. Measure how much of the ~21 ms after
   `present()` a windowed app can remove.
4. **Threading:** read and parse each pane's output on its own thread; the
   main thread only snapshots render state and draws. This waits for the
   terminal views to be merged (below) and lands in the shared view.
5. **Frame build:** redraw only rows that changed; cache shaped runs so
   Arabic costs close to ASCII after its first frame.
6. **Many panes:** share one GPU device, queue, glyph atlas and font cache
   across panes; idle panes cost nothing. Add a 9-pane benchmark.
7. **Startup and memory:** cache compiled pipelines and shaders, load fonts
   lazily, and break down the 93 MB at first frame.

### UI worker

1. Port round 2's render pacing (`550c792`) into `Nd7RenderSurface`.
2. Anchor IME composition on `nd7_surface_cursor_rect` (on `main` as
   `5be4492`).
3. Build the Rex-style chrome.
4. **Merge the terminal views:** move the benchmark modes
   (`--bench-latency`, `--bench-scroll`, `--bench-startup`) into the shell
   app so the renderer worker can drive it, then delete `apps/macos`. Ask the
   orchestrator before starting: the renderer worker uses `apps/macos` as its
   harness until then, and the orchestrator merges `feat/macos-ui-shell` into
   `main` at that point.

## Later

`nd7d`'s data plane (F1) is designed for batching and few copies from the
start, and joins the benchmark suite when it exists.
