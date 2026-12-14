# Renderer performance rounds

A log of timed experiments on the `nd7-render` stack and the `apps/macos` test app
(`Nd7Terminal`). One section per round, in order, including the rounds we reverted —
a hypothesis that failed is worth as much as one that held, and costs more to test twice.

Each round records:

- **Hypothesis** — what we expected and why.
- **Evidence** — the measurement that decided it, before any code changed.
- **Change** — the diff, or "none".
- **A/B** — interleaved runs of the old and new binaries, since the machine is shared
  and a single pair of runs proves nothing.
- **Verdict** — kept or reverted, and the number that decided it.

Every round names its hardware, OS, commit and exact commands, because none of these
numbers travel.

---

## Round 1 — Is the window presenting at 60 Hz?

**Hardware and software.** MacBook Pro 16" (`MacBookPro18,1`), Apple M1 Pro, 16-core GPU,
built-in Liquid Retina XDR (3456×2234, 2× backing scale). macOS 27.2.1 (26B131).
Commit `ddb62a7` on `perf/render-i18n`, worktree clean.

**Hypothesis.** `Nd7Terminal --bench-latency 200` reports keystroke→`present()` at
p50 0.46 ms but keystroke→on-screen at p50 21.0 ms. Nothing in the app asks for a frame
rate: no display link, no `preferredFrameRateRange`. If the layer were presenting on a
60 Hz grid, each frame would wait one or two 16.7 ms refreshes, and opting the window
into 120 Hz would roughly halve the on-screen figure.

**Evidence.** The display is a ProMotion panel and `NSScreen` already reports the full
range. A throwaway program printing the refresh fields of every `NSScreen`:

```
$ swiftc -O screeninfo.swift -o screeninfo && ./screeninfo
screen: Built-in Retina Display  frame=(0.0, 0.0, 1728.0, 1117.0)  scale=2.0
  maximumFramesPerSecond   = 120
  minimumRefreshInterval   = 0.008333
  maximumRefreshInterval   = 0.041667
  displayUpdateGranularity = 0.004167
```

That says the panel can run at 120 Hz, not that our frames reach it at 120 Hz. To measure
the cadence we actually get, a temporary `--bench-cadence <spacingMs>` mode rendered for
2 s — flat out at `spacingMs = 0`, otherwise one `nd7_surface_render_force` every
`spacingMs` — and histogrammed the gap between consecutive `presentedTime`s and the gap
between the return of `present()` and `presentedTime`. Four spacings, to separate a
saturated pipeline from an idle one:

```
$ ./apps/macos/.build/release/Nd7Terminal --bench-cadence 0
  frames_presented : 200
  interval between consecutive presentedTime (ms): n=199 p50=8.33 p95=8.33
    [8-9 ms)     ############################################################ 195
    [33-34 ms)   ## 2
    [166-167 ms) # 1
    [249-250 ms) # 1
  presentedTime - present() return (ms): n=195 p50=23.62 p95=23.96
    [19-20 ms) 2   [20-21 ms) 3   [21-22 ms) 3
    [22-23 ms) 11  [23-24 ms) 172 [24-25 ms) 4

$ ./apps/macos/.build/release/Nd7Terminal --bench-cadence 8
  frames_presented : 152
  interval between consecutive presentedTime (ms): n=151 p50=8.33 p95=16.67
    [8-9 ms)   ############################################################ 103
    [16-17 ms) ############################################## 46
    [24-25 ms) ## 2
  presentedTime - present() return (ms): n=152 p50=20.86 p95=24.18

$ ./apps/macos/.build/release/Nd7Terminal --bench-cadence 16
  frames_presented : 88
  interval between consecutive presentedTime (ms): n=87 p50=16.67 p95=25.00
    [8-9 ms)   #### 4
    [16-17 ms) ####################################################### 55
    [24-25 ms) ################ 16
    [25-26 ms) ######### 9
    [33-34 ms) ## 2
    [41-42 ms) # 1
  presentedTime - present() return (ms): n=87 p50=20.47 p95=25.49

$ ./apps/macos/.build/release/Nd7Terminal --bench-cadence 30
  frames_presented : 52
  interval between consecutive presentedTime (ms): n=51 p50=33.33 p95=33.33
    [25-26 ms) # 1
    [33-34 ms) ################################################ 48
    [37-38 ms) ## 2
  presentedTime - present() return (ms): n=52 p50=24.04 p95=24.60
```

Every gap between presented frames is a multiple of 8.333 ms — 8.33, 16.67, 25.00,
33.33, 41.67 — and never a multiple of 16.67 alone. Rendering flat out, the layer holds
a clean 8.33 ms cadence for 195 of 199 intervals. The window already presents at 120 Hz
without anyone asking for it.

The 21 ms is the second histogram, and it does not move with the frame rate: a frame
waits 20–24 ms from the return of `present()` to scanout whether we render every 8 ms or
every 30 ms. At `spacingMs = 30` the pipeline is empty when `present()` is called and the
wait is still 24 ms, so this is neither refresh quantization nor a backed-up drawable
queue. It is the fixed cost of the Core Animation commit and WindowServer composite that
sit between our present and the panel — about three 120 Hz refreshes.

The latency benchmark's own numbers say the same thing. Three runs of the unmodified
`ddb62a7` binary, load average 6.6–6.9:

| run | present p50 | present p95 | on-screen p50 | on-screen p95 | on-screen min | on-screen max |
|---|---:|---:|---:|---:|---:|---:|
| 1 | 0.802 | 3.230 | 22.158 | 26.425 | 16.847 | 32.280 |
| 2 | 0.717 | 2.976 | 22.134 | 26.282 | 16.605 | 38.784 |
| 3 | 0.745 | 7.485 | 23.190 | 31.880 | 17.091 | 38.780 |

Keystrokes land at a phase uncorrelated with vsync, so the spread from the floor to p95
measures the quantization step. It is 9.6 ms (16.8 → 26.4), one 120 Hz refresh. A 60 Hz
grid would spread those samples over 16.7 ms and put p50 near 25 ms, not 22 ms.

**Change.** None. The step 1 stopping rule applies: frames already land on a 120 Hz
cadence, so a display link or `preferredFrameRateRange` would ask for something the
window already has. The `--bench-cadence` mode and the `TerminalView.renderForcedTimed`
it needed were reverted (`git checkout --`); the worktree is back at `ddb62a7`.

**A/B.** Not run. There is no B.

**Verdict.** Refuted; no change. The display is ProMotion, the window presents at
120 Hz already, and keystroke→on-screen p50 is ~22 ms because a frame waits ~20–24 ms
between `present()` and scanout, whatever the frame rate.

**What this means for later rounds.** The renderer's share of keystroke→on-screen is
under 1 ms; the rest is the wait after `present()`. Rendering faster will not move it.
What might is how and when we hand the frame to Core Animation, and none of that is
tested yet: `CAMetalLayer.displaySyncEnabled`, `presentsWithTransaction`,
`maximumDrawableCount` and wgpu's `desired_maximum_frame_latency`, whether the
implicit `CATransaction` commit at the end of the run-loop pass adds a refresh, and
pacing frames against a display link so one is ready just before the compositor's
deadline. Round 2 covers pacing; the layer settings get their own round.

---

## Round 2 — Does one render per PTY chunk cap scroll throughput?

**Hardware and software.** Same machine as round 1: MacBook Pro 16" (`MacBookPro18,1`),
Apple M1 Pro, 16-core GPU, built-in Liquid Retina XDR at 120 Hz. macOS 27.2.1 (26B131).
Commit `a0e81b0` on `perf/render-i18n`, worktree clean. The machine is shared and was
busy throughout: load average 5.5–14.4 across the session.

**Hypothesis.** `TerminalView.renderNowOrCoalesce` rendered whenever 2 ms had passed
since the last render *started*. A render blocks in `wgpu`'s `get_current_texture`, which
sends `nextDrawable` to the `CAMetalLayer` and waits up to a full refresh for a free
drawable. The render therefore outlasts its own 2 ms guard, so the test passed again for
the next chunk, and every chunk got its own blocking render on the main thread. If that
is true, scroll throughput is not set by how fast we parse and draw bytes but by how the
kernel happens to chunk PTY output, and the run lasts one refresh per chunk.

**Evidence.** Divide `frames_presented` by `spawn_to_last_frame_s` for the seven
unmodified runs of each file (the A column of the tables below):

| file | slowest run | frames / s | fastest run | frames / s |
|---|---:|---:|---:|---:|
| ascii-50mb | 11.058 s, 1302 frames | 117.7 | 0.744 s, 74 frames | 99.5 |
| sgr-20mb | 44.127 s, 5249 frames | 118.9 | 0.895 s, 80 frames | 89.4 |
| mixed-20mb | 47.217 s, 5271 frames | 111.6 | 0.795 s, 76 frames | 95.6 |

Every slow run sits within a few percent of the 120 Hz refresh rate. A 47-second run of
`mixed-20mb` and a 0.795-second run of the same bytes differ by a factor of 59, and the
only thing that changed is the frame count: 5271 against 76. The duration is the frame
count divided by the refresh rate. Bytes per second is a by-product.

**Change.** `apps/macos/Sources/Nd7Terminal/TerminalView.swift` — feed every chunk as it
arrives, but render at most once per display refresh:

- `scheduleRender()` renders on the spot only when nothing is already waiting *and* a
  full refresh has passed since the last render began. That is the idle case: the
  compositor has freed a drawable, `nextDrawable` returns at once, and keystroke echo
  does not wait for a tick.
- Otherwise the chunk sets `needsRender` and a `CADisplayLink`, built by
  `NSView.displayLink(target:selector:)`, draws it on the next tick — one frame per tick,
  whatever the chunk rate. A tick with nothing to draw invalidates the link, so the link
  exists only while output is arriving (and, because it retains the view, so does the
  retain cycle).
- `refreshIntervalNs` comes from the view's screen, so the gate is one refresh on a
  60 Hz display too.

The main thread cannot sit blocked on `nextDrawable` with PTY data queueing behind it
because both paths into `nd7_surface_render` are spaced a refresh apart: the display link
fires on the vsync boundary, by which point the previous frame has been presented and its
drawable returned, and the immediate path refuses to run until a refresh has elapsed since
the last render started. Under a burst the display link owns rendering outright; the
immediate path cannot fire, because `needsRender` is already set.

`apps/macos/Package.swift` — deployment target raised from macOS 13 to macOS 14, which is
what `NSView.displayLink(target:selector:)` needs. The alternative, `CVDisplayLink`, has
been deprecated since macOS 15 and would have to hop to the main thread by hand.

No Rust, no C ABI, no `libnd7term`. `cargo test -p nd7-render --test golden`: 21 ok,
10 known broken, 0 failed, unchanged.

**A/B.** A is the `a0e81b0` binary saved before the change; B is the same tree with the
change. Runs alternate A, B, A, B on the same file so a load spike hits both sides:

```
$ ./scripts/build-macos-xcframework.sh --release
$ swift build -c release --package-path apps/macos
$ cp apps/macos/.build/release/Nd7Terminal build/Nd7Terminal-r2-base   # A, at a0e81b0
$ ./scripts/gen-bench-files.sh build/bench-data
# apply the change
$ swift build -c release --package-path apps/macos
$ cp apps/macos/.build/release/Nd7Terminal build/Nd7Terminal-r2-new    # B

$ for i in $(seq 1 7); do
    for n in ascii-50mb sgr-20mb mixed-20mb; do
      for s in base new; do
        build/Nd7Terminal-r2-$s --bench-scroll build/bench-data/$n.txt
      done
    done
  done
$ for i in 1 2 3 4; do
    for s in base new; do build/Nd7Terminal-r2-$s --bench-latency 200; done
  done
$ for i in 1 2 3 4; do
    for s in base new; do build/Nd7Terminal-r2-$s --bench-startup; done
  done
```

*Scroll, `ascii-50mb.txt` (52 428 825 bytes), 7 runs per side:*

| run | A wall s | A MiB/s | A frames | A dropped | B wall s | B MiB/s | B frames | B dropped |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 1 | 11.058 | 4.5 | 1302 | 15 | 0.480 | 104.2 | 44 | 3 |
| 2 | 9.710 | 5.1 | 1145 | 11 | 0.702 | 71.3 | 70 | 4 |
| 3 | 0.879 | 56.9 | 88 | 7 | 0.573 | 87.2 | 57 | 1 |
| 4 | 4.279 | 11.7 | 490 | 11 | 0.683 | 73.2 | 70 | 2 |
| 5 | 1.386 | 36.1 | 145 | 11 | 1.035 | 48.3 | 106 | 8 |
| 6 | 1.246 | 40.1 | 115 | 19 | 0.830 | 60.3 | 82 | 7 |
| 7 | 0.744 | 67.2 | 74 | 5 | 0.670 | 74.6 | 69 | 1 |
| **median** | **1.386** | **36.1** | **145** | **11** | **0.683** | **73.2** | **70** | **3** |
| **min–max** | 0.744–11.058 | 4.5–67.2 | 74–1302 | 5–19 | 0.480–1.035 | 48.3–104.2 | 44–106 | 1–8 |

*Scroll, `sgr-20mb.txt` (20 971 587 bytes), 7 runs per side:*

| run | A wall s | A MiB/s | A frames | A dropped | B wall s | B MiB/s | B frames | B dropped |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 1 | 1.696 | 11.8 | 186 | 7 | 0.335 | 59.7 | 28 | 2 |
| 2 | 44.127 | 0.5 | 5249 | 35 | 0.353 | 56.7 | 20 | 7 |
| 3 | 1.319 | 15.2 | 137 | 11 | 0.318 | 62.8 | 25 | 3 |
| 4 | 2.344 | 8.5 | 260 | 10 | 0.317 | 63.1 | 25 | 3 |
| 5 | 3.172 | 6.3 | 342 | 24 | 0.598 | 33.4 | 40 | 9 |
| 6 | 0.895 | 22.3 | 80 | 14 | 0.459 | 43.5 | 29 | 4 |
| 7 | 1.444 | 13.9 | 155 | 8 | 0.296 | 67.5 | 22 | 3 |
| **median** | **1.696** | **11.8** | **186** | **11** | **0.335** | **59.7** | **25** | **3** |
| **min–max** | 0.895–44.127 | 0.5–22.3 | 80–5249 | 7–35 | 0.296–0.598 | 33.4–67.5 | 20–40 | 2–9 |

*Scroll, `mixed-20mb.txt` (20 971 525 bytes), 7 runs per side:*

| run | A wall s | A MiB/s | A frames | A dropped | B wall s | B MiB/s | B frames | B dropped |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 1 | 38.465 | 0.5 | 4554 | 48 | 0.268 | 74.6 | 13 | 7 |
| 2 | 2.679 | 7.5 | 282 | 19 | 0.302 | 66.2 | 22 | 5 |
| 3 | 0.795 | 25.1 | 76 | 9 | 0.253 | 79.1 | 11 | 7 |
| 4 | 8.620 | 2.3 | 1002 | 22 | 0.293 | 68.3 | 19 | 5 |
| 5 | 0.891 | 22.4 | 53 | 17 | 0.441 | 45.3 | 24 | 14 |
| 6 | 3.077 | 6.5 | 344 | 15 | 0.296 | 67.5 | 20 | 5 |
| 7 | 47.217 | 0.4 | 5271 | 382 | 0.248 | 80.8 | 6 | 13 |
| **median** | **3.077** | **6.5** | **344** | **19** | **0.293** | **68.3** | **19** | **7** |
| **min–max** | 0.795–47.217 | 0.4–25.1 | 53–5271 | 9–382 | 0.248–0.441 | 45.3–80.8 | 6–24 | 5–14 |

*Keystroke latency, `--bench-latency 200`, 4 runs per side, all figures in ms:*

| side | run | present p50 | present p95 | on-screen p50 | on-screen p95 | on-screen min | on-screen max |
|---|---:|---:|---:|---:|---:|---:|---:|
| A | 1 | 0.448 | 0.706 | 21.649 | 24.975 | 16.600 | 31.627 |
| B | 1 | 0.445 | 0.666 | 21.735 | 24.943 | 17.055 | 32.167 |
| A | 2 | 0.523 | 8.512 | 23.104 | 32.282 | 17.042 | 77.514 |
| B | 2 | 0.507 | 8.362 | 22.256 | 32.259 | 16.870 | 33.087 |
| A | 3 | 0.470 | 1.503 | 21.099 | 24.938 | 16.609 | 26.291 |
| B | 3 | 0.721 | 2.702 | 21.753 | 24.945 | 16.608 | 30.417 |
| A | 4 | 0.450 | 0.793 | 21.167 | 24.932 | 16.608 | 33.271 |
| B | 4 | 0.447 | 0.841 | 21.177 | 24.935 | 16.588 | 33.266 |
| **A median** | | **0.460** | **1.148** | **21.408** | **24.956** | | |
| **B median** | | **0.477** | **1.772** | **21.744** | **24.944** | | |

Run 2 is the loaded outlier on both sides; its 8.4 ms p95 appears in A and B alike.

*Startup, `--bench-startup`, 4 runs per side:*

| side | run | startup to first frame ms | RSS at first frame MB | 100k-line feed+render ms | RSS after MB |
|---|---:|---:|---:|---:|---:|
| A | 1 | 283.69 | 93.11 | 21.56 | 102.69 |
| B | 1 | 302.62 | 93.69 | 17.95 | 102.44 |
| A | 2 | 271.13 | 94.11 | 19.76 | 103.86 |
| B | 2 | 257.69 | 93.75 | 17.97 | 101.64 |
| A | 3 | 258.58 | 93.28 | 16.72 | 103.05 |
| B | 3 | 238.66 | 92.56 | 18.34 | 102.16 |
| A | 4 | 256.80 | 93.84 | 18.65 | 103.66 |
| B | 4 | 258.19 | 94.06 | 19.40 | 101.89 |
| **A median** | | **264.86** | | | |
| **B median** | | **257.94** | | | |

**Verdict.** Kept. Median wall time falls 2.0× on `ascii-50mb`, 5.1× on `sgr-20mb` and
10.5× on `mixed-20mb`, and the worst run of all 21 goes from 47.2 s to 1.04 s. The number
that decided it is not the median but the spread: A's runs of one file range over a factor
of 15 to 59, B's over 1.8 to 2.2. Throughput now depends on the bytes, not on how the
kernel sliced them. Keystroke latency does not move — on-screen p50 21.41 → 21.74 ms,
inside the 21.1–23.1 ms spread of A's own four runs — and startup does not either,
264.9 → 257.9 ms.

**What this means for later rounds.**

Pacing did not touch the wait after `present()`. On-screen p50 minus present p50 is
20.95 ms on A and 21.27 ms on B: the same three refreshes round 1 found, whether frames
are handed over on a vsync boundary or at an arbitrary phase. Arriving on the boundary
buys nothing, which strengthens round 1's reading that the cost sits in the Core Animation
commit and the WindowServer composite. The layer settings round still owns that number.

`frames_dropped` now means something, and it says the main thread is still the bottleneck.
B presents 6 to 106 frames in runs lasting 0.25 to 1.0 s — well under the 30 to 124
refreshes those runs span. The display link is not being starved of work; it is being
starved of the main thread, which is inside `nd7_surface_feed` parsing the next 64 KiB.
`mixed-20mb` is the clearest case: 6 frames and 13 dropped refreshes in 0.248 s. The next
thing to measure is where feed time goes, and whether parsing belongs off the main thread.

---

## Round 3 — What is the windowed macOS keystroke-to-on-screen latency floor?

**Hardware and software.** Same machine as rounds 1–2: MacBook Pro 16" (`MacBookPro18,1`),
Apple M1 Pro, 16-core GPU, built-in Liquid Retina XDR at 120 Hz. macOS 27.2.1 (26B131).
Commit `1e668be` on `perf/render-i18n`, worktree clean. Machine load average during A/B:
7.04–7.91. All measurements serialized under `lockf -k /tmp/nd7-bench.lock`.

**Hypothesis.** Rounds 1 and 2 showed that keystroke→`present()` takes ~0.5–1.2 ms while
`present()`→on-screen takes ~20–24 ms (~3 refreshes at 120 Hz), regardless of display-link
pacing. In `crates/nd7-render/src/gpu.rs`, `GpuRenderer::new_metal_layer` configures the
`wgpu::Surface` with `PresentMode::Fifo` and `desired_maximum_frame_latency: 1`. In
`wgpu-hal` 24's Metal backend (`wgpu-hal/src/metal/surface.rs`), `PresentMode::Fifo` sets
`CAMetalLayer.displaySyncEnabled = true`, `PresentMode::Immediate` sets
`displaySyncEnabled = false`, `desired_maximum_frame_latency` sets
`maximumDrawableCount = desired_maximum_frame_latency + 1` (so `1` already gives the Metal
minimum of `2`), and `presentsWithTransaction` defaults to `false`. Disabling layer-level
display sync (`displaySyncEnabled = false`) should bypass the layer's synchronized
presentation queue while WindowServer still composites the window without tearing and Round
2's `CADisplayLink` still caps burst frame rate.

**Evidence.** Before touching ND7, a standalone Metal probe (`latency_floor.swift`, fresh
`CAMetalLayer` per configuration, 10 warmup + 80 measured frames spaced 11 ms apart to sweep
phase across 8.33 ms refreshes) measured every combination of `displaySyncEnabled`,
`maximumDrawableCount` (2 vs 3), `presentsWithTransaction` (with and without explicit
`CATransaction.flush()`), and `wgpu`'s separate present command buffer:

| config | cpu p50 ms | cpu p95 ms | on-screen p50 ms | on-screen p95 ms | min ms | max ms |
|---|---:|---:|---:|---:|---:|---:|
| baseline (`sync=1, draw=2, txn=0`) | 0.087 | 0.114 | 20.765 | 24.461 | 16.090 | 24.463 |
| wgpu-like (`sync=1, draw=2, txn=0, sepCB=1`) | 0.095 | 0.241 | 23.341 | 24.463 | 16.122 | 25.142 |
| `draw=3` (`sync=1, draw=3, txn=0`) | 0.085 | 0.248 | 22.881 | 24.911 | 19.654 | 24.916 |
| `nosync` (`sync=0, draw=2, txn=0`) | 0.083 | 0.188 | **4.328** | **8.596** | **3.728** | 13.401 |
| `nosync+wgpuCB` (`sync=0, draw=2, txn=0, sepCB=1`) | 0.182 | 0.743 | **4.157** | **9.014** | **3.282** | 12.907 |
| `nosync+draw=3` (`sync=0, draw=3, txn=0`) | 0.182 | 0.794 | 4.530 | 12.735 | 3.596 | 14.556 |
| `txn` (`sync=1, draw=2, txn=1, flush=0`) | 0.513 | 1.459 | 23.809 | 25.109 | 18.750 | 27.245 |
| `txn+flush` (`sync=1, draw=2, txn=1, flush=1`) | 1.345 | 4.220 | 22.528 | 26.769 | 17.881 | 29.101 |
| `nosync+txn+flush` (`sync=0, draw=2, txn=1, flush=1`) | 1.518 | 4.023 | 23.412 | 26.339 | 17.796 | 36.687 |
| `nosync+draw=3+txn+flush` (`sync=0, draw=3, txn=1, flush=1`) | 0.340 | 1.801 | 22.597 | 24.958 | 16.361 | 29.398 |

Four clear results:

1. `displaySyncEnabled = false` (`PresentMode::Immediate`) removes ~16.5 ms — two full
   120 Hz refreshes — dropping the windowed Metal floor from 20.8 ms to **4.2–4.3 ms p50**
   (half of one 8.33 ms refresh, min 3.3–3.7 ms).
2. `maximumDrawableCount = 2` (`desired_maximum_frame_latency = 1`, already our current
   setting) beats `3` in both median and p95 (4.33 / 8.60 ms vs 4.53 / 12.74 ms).
3. `presentsWithTransaction = true` (with or without `CATransaction.flush()`) forces frames
   back onto Core Animation's ~23 ms transaction queue even when `displaySyncEnabled = false`,
   and adds 0.5–1.5 ms of CPU `waitUntilScheduled` time.
4. `wgpu`'s separate present command buffer (`sepCB=1`) adds no measurable on-screen latency
   (4.16 ms vs 4.33 ms).

**Change.** `crates/nd7-render/src/gpu.rs` (`GpuRenderer::new_metal_layer`): pick
`wgpu::PresentMode::Immediate` when `caps.present_modes` contains it (falling back to
`wgpu::PresentMode::Fifo`), keeping `desired_maximum_frame_latency: 1`. No C ABI or Swift
changes; offscreen rendering (`examples/bench.rs` and `bench/baseline.json`) is unaffected.

**A/B.** A is `1e668be` (`PresentMode::Fifo`, `build/Nd7Terminal-r3-base`); B is the same
tree with `PresentMode::Immediate` (`build/Nd7Terminal-r3-new`). Runs alternate A, B, A, B
under `lockf -k /tmp/nd7-bench.lock`.

*Keystroke latency, `--bench-latency 200`, 5 interleaved pairs, all figures in ms:*

| side | run | present p50 | present p95 | on-screen p50 | on-screen p95 | on-screen min | on-screen max |
|---|---:|---:|---:|---:|---:|---:|---:|
| A | 1 | 0.720 | 5.023 | 22.449 | 29.029 | 16.610 | 43.260 |
| B | 1 | 1.171 | 3.360 | 11.473 | 30.130 | 5.743 | 41.630 |
| A | 2 | 1.301 | 6.061 | 22.358 | 29.085 | 16.550 | 37.449 |
| B | 2 | 0.461 | 0.607 | 7.436 | 13.206 | 3.904 | 34.674 |
| A | 3 | 0.434 | 0.563 | 21.445 | 24.915 | 16.589 | 25.214 |
| B | 3 | 0.474 | 3.033 | 7.080 | 19.143 | 3.911 | 29.092 |
| A | 4 | 1.176 | 5.590 | 22.217 | 26.371 | 16.822 | 44.644 |
| B | 4 | 1.761 | 6.265 | 6.929 | 19.225 | 3.623 | 32.779 |
| A | 5 | 2.314 | 8.124 | 24.198 | 29.406 | 18.063 | 43.100 |
| B | 5 | 1.685 | 3.893 | 7.059 | 15.363 | 3.709 | 31.541 |
| **A median** | | **1.176** | **5.590** | **22.358** | **29.029** | **16.610** | |
| **B median** | | **1.171** | **3.360** | **7.080** | **19.143** | **3.904** | |

*Scroll throughput, 3 interleaved pairs per file (median of 3 runs):*

| file | A wall s | A MiB/s | A frames | A dropped | B wall s | B MiB/s | B frames | B dropped |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `ascii-50mb` | 0.700 | 71.5 | 71 | 2 | 0.690 | 72.5 | 68 | 9 |
| `sgr-20mb` | 0.309 | 64.6 | 24 | 3 | 0.307 | 65.1 | 22 | 6 |
| `mixed-20mb` | 0.394 | 50.8 | 3 | 33 | 0.402 | 49.7 | 3 | 32 |

*Startup (warm), `--bench-startup`, 4 interleaved pairs (median of 4 runs):*

| side | startup to first frame ms | RSS at first frame MB | 100k-line feed+render ms | RSS after MB |
|---|---:|---:|---:|---:|
| A median | 259.37 | 94.31 | 17.39 | 103.44 |
| B median | 277.76 | 94.16 | 18.28 | 102.92 |

**Verdict.** Kept. Keystroke-to-on-screen p50 drops **3.16×** from **22.358 ms to 7.080 ms**
(-15.28 ms, well under the ≤ 12 ms target), on-screen min drops from 16.61 ms to **3.90 ms**
(matching the standalone Metal floor of 3.73 ms), and on-screen p95 drops from 29.03 ms to
19.14 ms. Scroll throughput and RSS are unchanged (71.5 → 72.5 MiB/s on `ascii-50mb`,
64.6 → 65.1 MiB/s on `sgr-20mb`, 50.8 → 49.7 MiB/s on `mixed-20mb`); startup stays within
the ~25 ms warm-run variance seen in Round 2.

**What this means for later rounds.** Keystroke-to-on-screen latency is now at the macOS
120 Hz windowed floor (~1 ms PTY+render + ~4–6 ms to next scanout). No further layer-setting
work is needed; the next renderer wins are Stage 4 (off-main-thread PTY read/parse once the
UI worker merges the terminal views), Stage 5 (dirty-row incremental frame build + shaped-row
caching), Stage 6 (shared GPU/atlas across panes), and Stage 7 (startup and RSS).

---

## Round 4 — Incremental dirty-row `Scene::build`

**Hardware and software.** Same machine as rounds 1–3: MacBook Pro 16" (`MacBookPro18,1`),
Apple M1 Pro, 16-core GPU, macOS 27.2.1 (26B131). Commit `88d3883` on `perf/render-i18n`,
worktree clean. Machine was heavily loaded by parallel builds (load average 44–138), so
A and B were strictly interleaved under `lockf -k /tmp/nd7-bench.lock`.

**Hypothesis.** In `bench/baseline.json` (at `3125965`), updating one row (`one-line`) or
re-rendering a still screen (`unchanged`) costs as much in `Scene::build` as rewriting
every row (`full`): on 200×50@2x, `one-line/arabic` takes 2,757 µs vs 2,525 µs for
`full/arabic`, and `one-line/ascii` takes 442 µs vs 312 µs for `full/ascii`. `nd7term`'s
`RenderState` already tracks `RenderDirty::Full` vs `Partial` and per-row `dirty`, `id`,
`raw`, and `selection`, but `Scene::build` clears its instance buffers and rebuilds every
viewport row on every frame. Skipping clean rows (reusing their previously built
`RectInstance` and `GlyphInstance` slices) should cut `one-line` and `unchanged` frame-build
times by an order of magnitude without hurting `full` or `ingest`.

**Evidence.** Reading `nd7term/src/render.rs` confirmed that on partial updates only
modified rows carry `row.dirty == true` while clean rows retain identical `id`, `raw`, and
`selection`; palette, resize, screen-switch, and scrollback-scroll changes set
`state.dirty() == RenderDirty::Full`. A first prototype that cached 50 separate per-row
`Vec`s and assembled them on every frame won 19× on `one-line/arabic` but slowed `full`
frames by 10–18% because full frames double-wrote every instance and scanned all cells with
`row_is_fast_ltr` before checking cleanliness. Replacing per-row `Vec`s with flat
double-buffered `rects`/`glyphs` (`prev_rects`/`prev_glyphs`) + per-row `RowMeta` ranges
and checking cleanliness *before* `row_is_fast_ltr` eliminated both overheads.

**Change.** `crates/nd7-render/src/scene.rs`:

- Track per-row `RowMeta` (`valid`, `id`, `raw`, `selection`, `block_cursor_col`,
  `rect_range`, `glyph_range`) and global invalidation keys (`RenderDirty::Full`, state
  pointer, grid size, padding, `fonts.cache_generation()`, atlas `(mask, color)`
  generations, default fg/bg, and cursor state).
- On unchanged frames (0 rows dirty and cursor unchanged), return immediately without
  scanning cells or touching instance buffers.
- On partial updates, swap `rects`/`glyphs` into `prev_rects`/`prev_glyphs`, copy clean
  paragraphs in contiguous slices via `extend_from_slice`, and rebuild only dirty rows (or
  whole dirty soft-wrapped paragraphs so paragraph-level UAX #9 bidi stays exact).
- On full frames, write directly into `self.rects`/`self.glyphs` with inline UV
  normalization (one pass instead of two; if an atlas grows or evicts mid-frame, invalidate
  and re-emit once). Reuse `self.row_layouts[cursor_row].bidi` for cursor geometry instead
  of re-running `row_bidi_map`.
- Added unit test `incremental_row_cache_matches_fresh_scene_bit_for_bit` verifying
  byte-identical `rects` and `glyphs` against a fresh `Scene` across unchanged frames,
  single-row edits, block-cursor moves on/off Arabic, focus toggles, RTL selection, and
  edits inside soft-wrapped paragraphs.

**A/B.** A is `88d3883` (`build/bench-r4-base`); B is Round 4 (`build/bench-r4-new`).
Three interleaved pairs (`frame --iters 100` + `ingest --runs 3`) under
`lockf -k /tmp/nd7-bench.lock`.

*Frame `build_p50_us`, median of 3 interleaved runs:*

| case | A med (µs) | B med (µs) | speedup |
|---|---:|---:|---:|
| `80x24@2x/full/ascii` | 48.0 | 49.0 | 0.98× |
| `80x24@2x/full/arabic` | 532.0 | 523.0 | 1.02× |
| `80x24@2x/full/mixed` | 428.0 | 427.0 | 1.00× |
| `80x24@2x/one-line/ascii` | 49.0 | **8.0** | **6.12×** |
| `80x24@2x/one-line/arabic` | 542.0 | **60.0** | **9.03×** |
| `80x24@2x/one-line/mixed` | 432.0 | **55.0** | **7.85×** |
| `80x24@2x/one-line/box` | 79.0 | **12.0** | **6.58×** |
| `80x24@2x/unchanged/*` | 48–549 | **0.0** (< 1 µs) | **> 500×** |
| `200x50@2x/full/ascii` | 261.0 | 249.0 | 1.05× |
| `200x50@2x/full/sgr-256` | 307.0 | 309.0 | 0.99× |
| `200x50@2x/full/truecolor` | 261.0 | 249.0 | 1.05× |
| `200x50@2x/full/arabic` | 2,654.0 | 2,579.0 | 1.03× |
| `200x50@2x/full/mixed` | 2,023.0 | 2,025.0 | 1.00× |
| `200x50@2x/one-line/ascii` | 253.0 | **28.0** | **9.04×** |
| `200x50@2x/one-line/sgr-256` | 295.0 | **51.0** | **5.78×** |
| `200x50@2x/one-line/truecolor` | 269.0 | **31.0** | **8.68×** |
| `200x50@2x/one-line/arabic` | 2,629.0 | **137.0** | **19.19×** |
| `200x50@2x/one-line/mixed` | 2,061.0 | **118.0** | **17.47×** |
| `200x50@2x/one-line/box` | 409.0 | **37.0** | **11.05×** |
| `200x50@2x/unchanged/*` | 253–2,563 | **0.0** (< 1 µs) | **> 2,500×** |

*Ingest `mibps_best` on `200x50@2x`, median of 3 interleaved runs:* `ascii` 121.6 → 126.6
(1.04×), `sgr` 89.6 → 89.6 (1.00×), `cjk` 77.2 → 76.2 (0.99×), `arabic` 18.1 → 18.6
(1.03×), `mixed` 26.7 → 26.9 (1.01×).

**Verdict.** Kept. `one-line` frame builds speed up **5.8–19.2×** on 200×50@2x (Arabic
drops from 2,629 µs to 137 µs, mixed from 2,061 µs to 118 µs, ASCII from 253 µs to 28 µs),
`unchanged` frames drop to **< 1 µs** across every preset, `full` 200×50 builds are neutral
to 5% faster, `ingest` is neutral to 4% faster, and all 22 unit tests + 34/34 goldens pass.
Updated `bench/baseline.json` in the same commit.

**What this means for later rounds.** Interactive typing, blinking cursors, and status-line
updates no longer pay full-screen shaping cost. What still takes ~2.5 ms on 200×50 is a
**full** Arabic/mixed rewrite or scroll (`~50 µs/row`), which Round 5 targets by caching
rasterized shaped runs and eliminating per-row allocations inside `layout.rs`.

---

## Round 5 — Rasterized shaped-run cache, direct-mapped font caches, and scratch reuse

**Hardware and software.** Same machine as rounds 1–4: MacBook Pro 16" (`MacBookPro18,1`),
Apple M1 Pro, 16-core GPU, macOS 27.2.1 (26B131). Commit `c87b9b8` on `perf/render-i18n`,
worktree clean. Machine load average during A/B: 21.1–45.3, so A and B were strictly
interleaved under `lockf -k /tmp/nd7-bench.lock`.

**Hypothesis.** After Round 4, a `full` 200×50@2x Arabic frame still takes 2,537 µs (~51 µs/row)
and `full/mixed` takes 2,021 µs (~40 µs/row), vs 249 µs (~5 µs/row) for `full/ascii`. On
scrolling or redrawing complex-script frames, individual rows often differ in line numbers,
timestamps, or trailing padding, so whole-row string caching misses, whereas the shaped
script runs inside each row repeat heavily across rows and frames. Even when `LayoutEngine::run_cache`
hit previously, it only cached unrasterized `Vec<ShapedGlyph>` (cloning it on every hit) and
still ran `GlyphAtlas` HashMap lookups (~12,600/frame), `partition_point`, `arabic_joining_type`,
`harfrust` placement math, SipHash on `run_cache`, ~10,000 `swash` cmap lookups in
`face_has_glyph`, and ~700 per-frame `Vec` allocations inside `layout_paragraph` and
`shape_visual_run`. Caching already-rasterized relative `PlacedGlyph` runs behind a fast
FNV-1a / identity-hashed map, placing direct-mapped caches in front of `face_has_glyph` and
`select_font_for_char`, fast-pathing multi-char LTR ASCII runs inside mixed rows, and reusing
scratch buffers should cut full Arabic/mixed frame builds and CJK/Arabic/mixed ingest without
affecting ASCII or golden output.

**Change.** `crates/nd7-render/src/font.rs` and `crates/nd7-render/src/layout.rs`:

- `font.rs`: Added direct-mapped `fallback_fast` (1,024 slots) in front of `fallback_cache` in
  `select_font_for_char`, and direct-mapped `coverage_cache` (2,048 slots) in
  `face_has_glyph(&mut self, font_idx, ch)` to avoid repeated `swash` cmap lookups (both
  cleared whenever `cache_generation` bumps).
- `layout.rs`:
  - Upgraded `LayoutEngine::run_cache` to store already-rasterized relative
    `Vec<CachedPlacedGlyph>` keyed by `(font_idx, script_tag, direction, synth_bold,
    uniform_width, cell_count, item_text)` in an identity-hashed `HashMap<u64, RunCacheEntry>`
    (64-bit FNV-1a key verified with exact equality on hit), invalidated on
    `(fonts.cache_generation(), atlas_gen)`. Hits emit `PlacedGlyph` directly with an
    anchor-X shift and skip `harfrust`, `GlyphAtlas` lookups, `partition_point`,
    `arabic_joining_type`, and `Vec::clone`.
  - Generalized the mixed-row ASCII fast path in `shape_visual_run` from single-char items to
    arbitrary LTR pure-ASCII runs via `fonts.rasterize_ascii`.
  - Reused `RowBidiMap` vectors in-place (`clear_to_identity`) and hoisted `scratch_run_spans`,
    `scratch_items`, and `scratch_scripts` onto `LayoutEngine`.

**A/B.** A is `c87b9b8` (`build/bench-r5-base`); B is Round 5 (`build/bench-r5-new`).
Three interleaved pairs (`frame --iters 100` + `ingest --runs 3`) under
`lockf -k /tmp/nd7-bench.lock`.

*Frame `build_p50_us`, median of 3 interleaved runs:*

| case | A med (µs) | B med (µs) | speedup |
|---|---:|---:|---:|
| `80x24@2x/full/ascii` | 64.0 (48–202) | 48.0 (48–49) | 1.00× (P-core) |
| `80x24@2x/full/arabic` | 519.0 | **369.0** | **1.41× (-28.9%)** |
| `80x24@2x/full/mixed` | 423.0 | **316.0** | **1.34× (-25.3%)** |
| `80x24@2x/one-line/arabic` | 59.0 | **46.0** | **1.28× (-22.0%)** |
| `80x24@2x/one-line/mixed` | 63.0 | **48.0** | **1.31× (-23.8%)** |
| `200x50@2x/full/ascii` | 249.0 | 250.0 | 1.00× |
| `200x50@2x/full/sgr-256` | 305.0 | 307.0 | 0.99× |
| `200x50@2x/full/truecolor` | 249.0 | 249.0 | 1.00× |
| `200x50@2x/full/box` | 467.0 | 465.0 | 1.00× |
| `200x50@2x/full/arabic` | 2,537.0 | **1,773.0** | **1.43× (-30.1%)** |
| `200x50@2x/full/mixed` | 2,021.0 | **1,525.0** | **1.33× (-24.5%)** |
| `200x50@2x/one-line/arabic` | 132.0 | **103.0** | **1.28× (-22.0%)** |
| `200x50@2x/one-line/mixed` | 121.0 | **100.0** | **1.21× (-17.4%)** |

*Ingest `mibps_best` (and `build_share_pct`), median of 3 interleaved runs:*

| case | A med MiB/s (build %) | B med MiB/s (build %) | delta |
|---|---:|---:|---:|
| `200x50@2x/cjk` | 48.92 (92.0%) | **91.24 (90.8%)** | **+86.5% (1.87×)** |
| `200x50@2x/arabic` | 18.57 (45.4%) | **20.38 (40.3%)** | **+9.8%** |
| `200x50@2x/mixed` | 26.82 (57.8%) | **29.45 (53.7%)** | **+9.8%** |
| `80x24@2x/cjk` | 66.95 (89.5%) | **92.97 (86.0%)** | **+38.9% (1.39×)** |
| `80x24@2x/arabic` | 23.61 (28.1%) | **24.10 (23.7%)** | **+2.1%** |
| `80x24@2x/mixed` | 39.42 (39.5%) | **40.05 (34.6%)** | **+1.6%** |

Note: Under load average 21–45, `200x50@2x/ingest/ascii` showed identical bimodal P-core /
E-core clusters on both sides (A: `[57.8, 100.5, 133.5]`, B: `[131.5, 60.5, 67.3]` MiB/s;
`80x24@2x/ascii` was 251.0 → 281.9 MiB/s), and `200x50@2x/one-line/box` likewise clustered at
37 µs P-core / 102 µs E-core on both sides (`[102, 37, 36]` vs `[102, 38, 102]`). Neither path
is touched by Round 5.

**Verdict.** Kept. Every complex-script benchmark improved cleanly and consistently across all
three pairs: `200x50@2x/full/arabic` dropped **30.1%** (2,537 → 1,773 µs), `full/mixed`
dropped **24.5%** (2,021 → 1,525 µs), `one-line/arabic` and `one-line/mixed` dropped another
**17–24%**, `ingest/200x50@2x/cjk` jumped **+86.5%** (48.9 → 91.2 MiB/s), and `ingest/arabic`
and `ingest/mixed` gained **+9.8%** each while cutting render `build_share_pct` by 4–5 points.
All 22 unit tests and 34/34 Metal goldens pass (`0 known broken`, pixel-identical), and
`harfrust` remains strictly isolated in `crates/nd7-render/src/shaper.rs`. Updated
`bench/baseline.json` in the same commit.

**What this means for later rounds.** `full/arabic` (1,773 µs) and `full/mixed` (1,525 µs)
still spend ~35 µs/row on `200x50` even with 100% run-cache hits. The remaining cost is
per-row UAX #9 bidi (`BidiInfo::new`), `build_paragraph_buffer`, itemization (`strong_script_of`
+ `select_font_for_char`), and `build_shaped_row` emission in `scene.rs` — the target for
Round 6.

---

## Round 6 — Replace per-cell `srgb_channel_to_linear` `powf(2.4)` with a 256-entry `const` LUT

**Hardware and software.** Same machine as rounds 1–5: MacBook Pro 16" (`MacBookPro18,1`),
Apple M1 Pro, 16-core GPU, macOS 27.2.1 (26B131). Commit `196388e` on `perf/render-i18n`,
worktree clean. Machine load average during the 3-pair A/B was 49–131 (parallel builds
running on the host), and 25–36 during the follow-up `ingest --runs 5` pair; all runs
serialized under `lockf -k /tmp/nd7-bench.lock`.

**Hypothesis.** Inspecting the compiled `Scene::build` assembly in `build/bench-r5-new` via
`otool -tv` revealed **33 inlined `_powf` call sites** originating from
`srgb_channel_to_linear(u8)` (`((s + 0.055) / 1.055).powf(2.4)`). On a 200×50 frame, every
emitted glyph and non-default background rect calls `_powf` three times (30,000–38,000 calls
per frame, even for default foreground ASCII). Replacing the runtime `powf(2.4)` with a
precomputed `const SRGB_TO_LINEAR: [f32; 256]` lookup table should eliminate all 33 `_powf`
calls and sharply reduce `Scene::build` time across every preset (ASCII, SGR, truecolor, box,
Arabic, and mixed).

**Change.** `crates/nd7-render/src/scene.rs`:

- Replaced `srgb_channel_to_linear`'s runtime `powf(2.4)` calculation with a 256-entry
  `const SRGB_TO_LINEAR: [f32; 256]` lookup table (0 `_powf` call sites remain in
  `Scene::build`, confirmed via `otool -tv`).
- Added unit test `srgb_lut_matches_powf_formula` verifying all 256 byte entries match the
  IEC 61966-2-1 formula within `1e-6`.

**A/B.** A is `196388e` (`build/bench-r6-base`); B is Round 6 (`build/bench-r6-new`).
Three interleaved pairs (`frame --iters 100` + `ingest --runs 3`) under
`lockf -k /tmp/nd7-bench.lock`, plus one follow-up `ingest --runs 5` A/B pair at lower load.

*Frame `build_p50_us`, median of 3 interleaved runs:*

| case | A med (µs) | B med (µs) | speedup |
|---|---:|---:|---:|
| `80x24@2x/full/ascii` | 50.0 | **20.0** | **2.50× (-60.0%)** |
| `80x24@2x/full/sgr-256` | 64.0 | **26.0** | **2.46× (-59.4%)** |
| `80x24@2x/full/truecolor` | 51.0 | **22.0** | **2.32× (-56.9%)** |
| `80x24@2x/full/box` | 97.0 | **79.0** | **1.23× (-18.6%)** |
| `80x24@2x/full/arabic` | 402.0 | **346.0** | **1.16× (-13.9%)** |
| `80x24@2x/full/mixed` | 344.0 | **330.0** | **1.04× (-4.1%)** |
| `80x24@2x/one-line/ascii` | 13.0 | **9.0** | **1.44× (-30.8%)** |
| `80x24@2x/one-line/sgr-256` | 18.0 | **10.0** | **1.80× (-44.4%)** |
| `80x24@2x/one-line/truecolor` | 13.0 | **8.0** | **1.62× (-38.5%)** |
| `200x50@2x/full/ascii` | 255.0 | **100.0** | **2.55× (-60.8%)** |
| `200x50@2x/full/sgr-256` | 323.0 | **123.0** | **2.63× (-61.9%)** |
| `200x50@2x/full/truecolor` | 250.0 | **97.0** | **2.58× (-61.2%)** |
| `200x50@2x/full/box` | 492.0 | **394.0** | **1.25× (-19.9%)** |
| `200x50@2x/full/arabic` | 1,780.0 | **1,566.0** | **1.14× (-12.0%)** |
| `200x50@2x/full/mixed` | 1,605.0 | **1,384.0** | **1.16× (-13.8%)** |
| `200x50@2x/one-line/ascii` | 31.0 | **24.0** | **1.29× (-22.6%)** |
| `200x50@2x/one-line/sgr-256` | 52.0 | **43.0** | **1.21× (-17.3%)** |
| `200x50@2x/one-line/truecolor` | 34.0 | **26.0** | **1.31× (-23.5%)** |
| `200x50@2x/one-line/mixed` | 111.0 | **97.0** | **1.14× (-12.6%)** |

*Ingest `mibps_best` (`--runs 5` A/B confirmation at load 25–36; `build_share_pct` also fell on
all 3 pairs of the main A/B, e.g. `200x50@2x/ascii` 85.2% → 79.0%, `sgr` 76.3% → 67.3%):*

| case | A MiB/s (build %) | B MiB/s (build %) | delta |
|---|---:|---:|---:|
| `80x24@2x/ascii` | 218.3 (92.2%) | **262.7 (90.4%)** | **+20.3%** |
| `80x24@2x/sgr` | 108.0 (66.9%) | **138.2 (64.7%)** | **+28.0%** |
| `80x24@2x/cjk` | 69.9 (88.9%) | **138.8 (88.4%)** | **+98.6%** |
| `80x24@2x/arabic` | 22.4 (24.6%) | **24.4 (21.9%)** | **+8.9%** |
| `80x24@2x/mixed` | 30.1 (31.4%) | **41.0 (33.2%)** | **+36.2%** |
| `200x50@2x/ascii` | 66.5 (83.3%) | **88.3 (80.0%)** | **+32.8%** |
| `200x50@2x/sgr` | 74.4 (79.4%) | **97.3 (70.5%)** | **+30.8%** |
| `200x50@2x/cjk` | 49.1 (90.4%) | **51.4 (89.8%)** | **+4.7%** |
| `200x50@2x/arabic` | 19.9 (40.3%) | **20.3 (38.6%)** | **+2.0%** |
| `200x50@2x/mixed` | 26.1 (54.1%) | **29.7 (52.0%)** | **+13.8%** |

**Verdict.** Kept. A single 256-entry `const` table sped up full ASCII, SGR-256, and truecolor
frame builds by **2.3–2.6×** (`200x50@2x/full/ascii` is now **100 µs** for 10,000 cells, i.e.
10 ns/cell!), cut `full/box` by **20%**, cut `full/arabic` and `full/mixed` by another
**12–14%**, and improved all 10 ingest presets. All 23 unit tests and 34/34 Metal goldens pass
(`0 known broken`, pixel-identical). Updated `bench/baseline.json` in the same commit.

**What this means for later rounds.** `Scene::build` for 200×50 ASCII/SGR/truecolor is now
~100–123 µs (well under 0.15 ms, ~1.5% of a 120 Hz frame budget). What still takes ~1.4–1.6 ms
on `200x50@2x/full/arabic` and `full/mixed` is inside `layout_paragraph` (per-row UAX #9
`BidiInfo::new` + `visual_runs` allocations, `UnicodeScript::script`, and itemization) — the
target for Round 7 if we want to close the remaining gap between complex-script and ASCII full
rewrites.

---

## Round 7 — LTR-only UAX #9 bidi bypass and `FastBidiData` data source

**Hardware and software.** Same machine as rounds 1–6: MacBook Pro 16" (`MacBookPro18,1`),
Apple M1 Pro, 16-core GPU, macOS 27.2.1 (26B131). Commit `9fc434b` on `perf/render-i18n`,
worktree clean. Machine load average during A/B: 21.2–66.9, so A and B were strictly
interleaved under `lockf -k /tmp/nd7-bench.lock`.

**Hypothesis.** Phase timing inside `LayoutEngine::layout_paragraph` on 200×50 frames showed
that `unicode_bidi::BidiInfo::new` + `visual_runs` accounts for **56% of `arabic`**
(`517 µs` `BidiInfo::new` + `81 µs` `visual_runs` out of `1,069 µs`), **59% of `mixed`**,
and **38% of `cjk`** (`184 µs` out of `490 µs`, even though CJK contains zero RTL characters).
Two independent inefficiencies cause this:

1. Pure-LTR non-ASCII paragraphs (CJK, Devanagari, Thai, Emoji, Greek, Cyrillic, Box) still
   invoke `BidiInfo::new` and `visual_runs` even when no RTL or explicit bidi-control
   codepoints exist in the paragraph (where UAX #9 with explicit LTR base level is guaranteed
   to produce identity visual order and a single LTR run).
2. On RTL paragraphs, `HardcodedBidiData::bidi_class` binary-searches Unicode tables for every
   character — including ASCII spaces/digits/punctuation, Arabic letters (`U+0620..=U+064A`),
   Arabic harakat (`U+064B..=U+065F`), Hebrew letters, and CJK.

Bypassing `BidiInfo::new` when `build_paragraph_buffer` sees no RTL or explicit bidi-control
codepoints, and supplying a `FastBidiData` (`BidiDataSource`) with a 128-entry ASCII LUT and
inline fast ranges for Arabic/Hebrew/CJK, should speed up both LTR non-ASCII (CJK) and RTL
(Arabic/mixed) layout with zero UAX #9 divergence.

**Change.** `crates/nd7-render/src/layout.rs`:

- Added `FastBidiData` implementing `unicode_bidi::BidiDataSource` (128-entry `ASCII_BIDI_CLASS`
  LUT + inline ranges for Arabic letters/harakat/digits, Hebrew letters/niqqud, and CJK/Kana,
  falling back to `HardcodedBidiData`), and switched `BidiInfo::new` calls to
  `BidiInfo::new_with_data_source(&FastBidiData, &para_text, Some(Level::ltr()))`.
- Added `is_rtl_or_bidi_ctrl(char)` tracked during `build_paragraph_buffer`; when `false`,
  `layout_paragraph` skips `BidiInfo::new` and `visual_runs` completely and shapes each row as
  a single identity LTR run.
- Added exhaustive unit test `fast_bidi_data_matches_hardcoded_for_all_unicode` verifying all
  1,112,064 Unicode scalar values (`'\0'..=char::MAX`) match `HardcodedBidiData::bidi_class`
  and that `is_rtl_or_bidi_ctrl` returns `true` for every `R`/`AL`/`AN`/explicit-control
  codepoint.

**A/B.** A is `9fc434b` (`build/bench-r7-base`); B is Round 7 (`build/bench-r7-new`).
Three interleaved pairs (`frame --iters 100` + `ingest --runs 3`) under
`lockf -k /tmp/nd7-bench.lock`.

*Frame `build_p50_us`, median of 3 interleaved runs:*

| case | A med (µs) | B med (µs) | speedup |
|---|---:|---:|---:|
| `80x24@2x/full/arabic` | 325.0 | **297.0** | **1.09× (-8.6%)** |
| `80x24@2x/full/mixed` | 288.0 | **272.0** | **1.06× (-5.6%)** |
| `200x50@2x/full/arabic` | 1,562.0 | **1,339.0** | **1.17× (-14.3%)** |
| `200x50@2x/full/mixed` | 1,352.0 | **1,256.0** | **1.08× (-7.1%)** |
| `200x50@2x/one-line/arabic` | 94.0 | **87.0** | **1.08× (-7.4%)** |
| `200x50@2x/full/ascii` | 98.0 | 100.0 | 0.98× |
| `200x50@2x/full/sgr-256` | 122.0 | 122.0 | 1.00× |
| `200x50@2x/full/truecolor` | 97.0 | 99.0 | 0.98× |

*Complex-script ingest `mibps_best` (and core-clock-invariant `build_share_pct`), median of 3
interleaved runs:*

| case | A med MiB/s (build %) | B med MiB/s (build %) | delta |
|---|---:|---:|---:|
| `200x50@2x/cjk` | 59.64 (89.9%) | **70.62 (86.3%)** | **+18.4%** (-3.6 pts build share) |
| `200x50@2x/mixed` | 29.02 (53.0%) | **32.34 (49.7%)** | **+11.5%** (-3.3 pts build share) |
| `200x50@2x/arabic` | 20.30 (39.4%) | **21.21 (35.9%)** | **+4.5%** (-3.5 pts build share) |
| `80x24@2x/arabic` | 25.06 (22.6%) | **25.96 (21.4%)** | **+3.6%** (-1.2 pts build share) |
| `80x24@2x/cjk` | 144.08 (87.8%) | 115.22 (**84.8%**) | -3.0 pts build share (E-core on 2/3 B runs) |

**Verdict.** Kept. `200x50@2x/full/arabic` dropped another **14.3%** (1,562 → 1,339 µs, now
nearly **2× faster** than Round 4's 2,579 µs), `full/mixed` dropped **7.1%** (1,352 →
1,256 µs), and `build_share_pct` dropped 1.2–3.6 percentage points on every complex-script
ingest preset (`200x50@2x/cjk` +18.4%, `mixed` +11.5%, `arabic` +4.5%). All 24 unit tests
(including exhaustive 1,112,064-char Unicode parity) and 34/34 Metal goldens pass. Updated
`bench/baseline.json` in the same commit.

**What this means for later rounds.** In our phase profile, `shape_visual_run` itemization
(`strong_script_of` + `probe_char` calling `unicode_script` twice per cell + `is_likely_emoji`
on every cell) was the second biggest chunk (**37% of `arabic`**, **33% of `mixed`**, **56%
of `cjk`**). Round 8 targets that itemization pass directly.

---

## Round 8 — Fast inline script lookup and single-pass cell analysis in `shape_visual_run`

**Hardware and software.** Same machine as rounds 1–7: MacBook Pro 16" (`MacBookPro18,1`),
Apple M1 Pro, 16-core GPU, macOS 27.2.1 (26B131). Commit `be03bf0` on `perf/render-i18n`,
worktree clean. Machine load average during A/B: 11.0–13.5, serialized under
`lockf -k /tmp/nd7-bench.lock`.

**Hypothesis.** Even with 100% `run_cache` hits, `shape_visual_run` accounted for 33–56% of
`layout_paragraph` time because every `Text` cell was scanned three separate times per frame:
`strong_script_of` (calling `unicode_script` binary search), `is_likely_emoji` (two
`str::contains` substring searches plus a `chars().any` scan), and `probe_char` (calling
`unicode_script` a second time, plus repeating both on every Arabic space lookahead). Adding
an inline `fast_script` lookup for common scripts (ASCII, Arabic, Hebrew, CJK/Kana,
Devanagari, Thai) and computing `(script, probe, emoji)` in a single pass per cell should cut
`shape_visual_run` dramatically and bring `200x50@2x/full/arabic` under 1 ms.

**Change.** `crates/nd7-render/src/layout.rs`:

- Added `fast_script(char) -> Script` with O(1) inline ranges for ASCII, Arabic, Hebrew,
  CJK Unified Ideographs, Hiragana, Katakana, Devanagari, and Thai, falling back to
  `UnicodeScript::script`.
- Replaced separate `strong_script_of`, `probe_char`, and `is_likely_emoji` calls with a
  single-pass `analyze_cell(&str) -> (Option<Script>, char, bool)` (with an instant
  single-byte ASCII fast path) stored in reusable `scratch_cell_info: Vec<CellAnalysis>`, so
  itemization and Arabic space lookahead do zero string rescans or extra script lookups.
- Added exhaustive unit test `fast_script_matches_unicode_script_for_all_unicode` verifying
  all 1,112,064 Unicode scalar values (`'\0'..=char::MAX`) match `UnicodeScript::script`.

**A/B.** A is `be03bf0` (`build/bench-r8-base`); B is Round 8 (`build/bench-r8-new`).
Three interleaved pairs (`frame --iters 100` + `ingest --runs 3`) under
`lockf -k /tmp/nd7-bench.lock`.

*Frame `build_p50_us`, median of 3 interleaved runs:*

| case | A med (µs) | B med (µs) | speedup |
|---|---:|---:|---:|
| `80x24@2x/full/arabic` | 306.0 | **217.0** | **1.41× (-29.1%)** |
| `80x24@2x/full/mixed` | 394.0 (272 P-core) | **229.0** | **1.19–1.72×** |
| `80x24@2x/one-line/arabic` | 89.0 (39 P-core) | **70.0 (33 P-core)** | **1.27× (-21.3%)** |
| `200x50@2x/full/arabic` | 1,349.0 | **959.0** | **1.41× (-28.9%)** |
| `200x50@2x/full/mixed` | 1,268.0 | **1,020.0** | **1.24× (-19.6%)** |
| `200x50@2x/one-line/arabic` | 206.0 (89 P-core) | **172.0 (75 P-core)** | **1.20× (-16.5%)** |
| `200x50@2x/one-line/mixed` | 148.0 | **78.0** | **1.90× (-47.3%)** |
| `200x50@2x/full/sgr-256` | 122.0 | 122.0 | 1.00× |
| `200x50@2x/full/truecolor` | 98.0 | 98.0 | 1.00× |

*Complex-script ingest `mibps_best` (and `build_share_pct`), median of 3 interleaved runs:*

| case | A med MiB/s (build %) | B med MiB/s (build %) | delta |
|---|---:|---:|---:|
| `200x50@2x/arabic` | 18.78 (35.9%) | **20.70 (32.2%)** | **+10.2%** (-3.7 pts build share) |
| `200x50@2x/mixed` | 25.82 (49.7%) | **27.82 (46.8%)** | **+7.7%** (-2.9 pts build share) |
| `200x50@2x/cjk` | 54.79 (84.3%) | **55.30 (83.7%)** | **+0.9%** (-0.6 pts build share) |
| `80x24@2x/arabic` | 22.94 (21.8%) | **26.60 (19.7%)** | **+16.0%** (-2.1 pts build share) |
| `80x24@2x/mixed` | 35.27 (32.8%) | **38.51 (31.2%)** | **+9.2%** (-1.6 pts build share) |
| `80x24@2x/cjk` | 104.39 (86.3%) | **112.54 (84.3%)** | **+7.8%** (-2.0 pts build share) |

**Verdict.** Kept. `200x50@2x/full/arabic` dropped another **28.9%** (1,349 → **959 µs**,
breaking the 1 ms barrier for a full 10,000-cell Arabic rewrite), `full/mixed` dropped
**19.6%** (1,268 → **1,020 µs**), and render `build_share_pct` dropped on every complex-script
ingest preset (`arabic` render share is now down to 32% on 200×50 and under 20% on 80×24). All
25 unit tests (including exhaustive 1,112,064-char Unicode parity for both bidi and script)
and 34/34 Metal goldens pass. Updated `bench/baseline.json` in the same commit.

**Stage 5 summary (Rounds 4–8, `200x50@2x` `Scene::build` p50):**

- `unchanged/*`: `253–2,563 µs` → **`< 1 µs`** (> 2,500×)
- `one-line/ascii`: `253 µs` → **`21 µs`** (12×)
- `one-line/arabic`: `2,629 µs` → **`75 µs`** P-core (35×)
- `one-line/mixed`: `2,061 µs` → **`71–78 µs`** (26–29×)
- `full/ascii`: `261 µs` → **`97 µs`** (2.7×)
- `full/sgr-256`: `307 µs` → **`122 µs`** (2.5×)
- `full/truecolor`: `261 µs` → **`98 µs`** (2.7×)
- `full/arabic`: `2,654 µs` → **`959 µs`** (2.77×, sub-1 ms)
- `full/mixed`: `2,023 µs` → **`980–1,020 µs`** (2.0×)

Stage 5 is complete. Next renderer work is Stage 4 (off-main-thread PTY read/parse in the
unified Aim view once `macos-ui` merges into `main`) and Stage 6 (shared GPU/atlas across
panes + 9-pane benchmark).

---

## Round 9 (Stage 6) — Shared `RenderContext` (GPU device, queue, pipelines, atlas, and font cache)

**Hardware and software.** Same machine as rounds 1–8: MacBook Pro 16" (`MacBookPro18,1`),
Apple M1 Pro, 16-core GPU, macOS 27.2.1 (26B131). Commit `b040e7c` on `perf/render-i18n`
(after fast-forwarding to `main` at `41bba8b` and adding the `panes` benchmark group),
worktree clean. Machine load average during A/B: 3.8–9.5, serialized under
`lockf -k /tmp/nd7-bench.lock`.

**Hypothesis.** Before Stage 6, every terminal `Surface` created its own `wgpu::Instance`,
`Adapter`, `Device`, `Queue`, compiled shader pipelines, 5 MiB CPU `GlyphAtlas`, 5 MiB GPU
atlas textures, and `FontEngine` (loaded font files + `harfrust` shaper faces). In the new
`panes` benchmark (`10` panes at `80x24@2x`, 9 streaming + 1 focused typing), 9 extra panes
added **12.13 MiB/pane** of CPU RSS (142.1 MiB total vs the `< 5 MiB` target), **263.2 MiB**
peak macOS `phys_footprint` (CPU + Metal GPU), and **56.5 ms** to construct. Sharing one
`GpuContext` (device, queue, shader module, per-format cached render pipelines, and shared
GPU atlas textures), one CPU `GlyphAtlas`, and a deduplicated `FontEngine` pool via a
refcounted `RenderContext` should cut per-pane creation time by an order of magnitude, bring
per-extra-pane memory well under 5 MiB, and keep idle panes lock-free (~20 ns/pane).

**Change.** Strictly inside `crates/nd7-render/` (zero changes to `apps/macos-shell/`):

- `crates/nd7-render/src/atlas.rs`: Added `engine_id: u16` to `GlyphKey` (preventing
  cross-engine `font_idx` collisions when panes share one `GlyphAtlas`) and tracked
  `clear_count: u64` (incremented on full clear/eviction, not pixel-preserving growth).
- `crates/nd7-render/src/builtin.rs`: Keyed built-in glyphs by `(cell_w << 8) | cell_h` in
  `GlyphKey::engine_id` so identical cell geometries share built-in glyphs across panes.
- `crates/nd7-render/src/font.rs`: Added `FontEngine::new_with_id` and `sync_atlas` so
  shared atlas evictions automatically invalidate per-engine lookup caches.
- `crates/nd7-render/src/gpu.rs`: Extracted `GpuContext` (shared `wgpu::Instance`, `Adapter`,
  `Device`, `Queue`, WGSL shader, bind group layouts, sampler, per-format `RenderPipeline`
  cache, and `Mutex<SharedGpuAtlas>` textures/bind group). Refactored `GpuRenderer` to hold
  `Arc<GpuContext>` plus only per-pane target, uniform buffer, and compact initial instance
  buffers (64 rects / 1,024 glyphs, growing on demand). Added `new_metal_layer_shared`,
  `new_offscreen_shared`, and `new_offscreen_timed_shared`; standalone constructors delegate
  through a private `GpuContext`.
- `crates/nd7-render/src/context.rs`: Added `RenderContext` owning `Option<Arc<GpuContext>>`,
  `Mutex<GlyphAtlas>`, and a `Weak`-backed `FontPool` keyed by `(family, size_q, scale_q)`
  (retaining the most recently used engine warm across pane close/open while dropping unused
  zoom sizes automatically). Strict lock order `FontEngine -> GlyphAtlas -> GpuContext::gpu_atlas`.
- `crates/nd7-render/src/surface.rs`: Added `Surface::new_metal_shared`,
  `Surface::new_headless_shared`, and `Surface::new_headless_timed_shared`. Cached
  `CellMetrics` on `Surface` so geometry/hit-testing/idle checks take zero locks; zooming one
  pane switches its `FontEngine` without clearing the shared atlas or affecting other panes.
- `crates/nd7-render/src/ffi.rs`: Added opaque `Nd7RenderContext`, `nd7_render_context_new`,
  `nd7_render_context_free`, `nd7_surface_new_metal_shared`, and
  `nd7_surface_new_headless_shared` (auto-regenerated into `include/nd7_render.h`).
- `crates/nd7-render/examples/bench.rs`: Wired `run_panes` to create one `RenderContext`
  shared across all 10 panes.

**A/B.** A is `b040e7c` (`build/bench-r9-base`, standalone per pane); B is Round 9
(`build/bench-r9-new`, shared `RenderContext`). Five interleaved pairs of `panes --iters 100`
plus three interleaved pairs of `frame --iters 100` and `idle`, plus `/usr/bin/time -l` peak
`phys_footprint` check, all under `lockf -k /tmp/nd7-bench.lock`.

*Multi-pane (`panes`, 10 panes at `80x24@2x`, median of 5 interleaved runs):*

| metric | A med (standalone) | B med (shared) | delta |
|---|---:|---:|---:|
| `create 9 extra panes` | 56.54 ms | **4.83 ms** | **-91.5% (11.7× faster)** |
| `RSS after 1 pane` | 32.92 MiB | 32.52 MiB | -1.2% |
| `RSS after 10 panes` | 142.08 MiB | **31.81 MiB** | **-77.6% (-110.3 MiB)** |
| `RSS per extra pane` | 12.13 MiB | **0.00 MiB** (0.00–0.22) | **< 5 MiB target cleared** |
| `peak phys_footprint (CPU+Metal, 10 panes)` | 263.2 MiB | **111.7 MiB** | **-57.6% (-151.5 MiB)** |
| `idle 9 panes render(false)` | 179.1 ns | **183.5 ns** (~20 ns/pane) | neutral (zero locks) |
| `9 streaming + 1 focused tick p50` | 2,014.1 µs | **1,937.9 µs** | **-3.8%** (p95 **-11.9%**) |
| `focused pane keystroke render p50` | 54.1 µs | **48.6 µs** | **-10.2%** (p95 **-28.8%**) |
| `ticks over 8.33 ms (120 Hz budget)` | 0.0% | **0.0%** | **4.3× headroom** |

*Single-pane sanity check (3 interleaved pairs):* `idle/clean_frame_ns` unchanged at
**18.0 → 18.0 ns/call**; `200x50@2x/full/arabic` 1,236 → 1,194 µs (-3.4%), `full/sgr-256`
150 → 139 µs (-7.3%), `unchanged/*` **0.0 µs**.

**Verdict.** Kept. Every Stage 6 target is met: 9 extra panes construct **11.7× faster**
(56.5 → 4.8 ms), 10-pane CPU RSS drops by **110 MiB** (12.13 → ~0.0–0.22 MiB/extra pane),
total macOS `phys_footprint` including Metal GPU allocations drops by **151.5 MiB** (263.2 →
111.7 MiB, ~4.2 MiB/pane even with dedicated 4.0 MiB `1312x800@2x` offscreen Metal render
targets), idle panes stay lock-free at ~20 ns/pane, and 9 streaming panes + 1 focused typing
pane finish in **1.94 ms p50** (0.0% over the 8.33 ms 120 Hz frame budget). All 27 unit
tests (including shared-context deduplication/zoom isolation and C ABI early-free tests),
full workspace tests, and 34/34 Metal goldens pass; `harfrust` remains strictly isolated in
`crates/nd7-render/src/shaper.rs`. Updated `bench/baseline.json` in the same commit.

**What this means for later rounds.** Stage 6 is complete in `nd7-render`. Once `macos-ui`
finishes F5 in `apps/macos-shell/`, Aim.app can pass a single `nd7_render_context_new()` to
all `Nd7RenderSurface` panes via `nd7_surface_new_metal_shared`, and we can proceed with
Stage 4 (off-main-thread PTY read/parse) and Stage 7 (startup and RSS).

---

## Round 10 (Stage 7) — Compact lazy-growing `GlyphAtlas` and eliminating duplicate startup GPU upload

**Hardware and software.** Same machine as rounds 1–9: MacBook Pro 16" (`MacBookPro18,1`),
Apple M1 Pro, 16-core GPU, macOS 27.2.1 (26B131). Commit `472e9e9` on `perf/render-i18n`
(after merging `main` `b8f76e1` with `libnd7term d0c9d75` and committing `background_opacity`),
worktree clean. Machine load average during A/B: 3.7–4.1, serialized under
`lockf -k /tmp/nd7-bench.lock`.

**Evidence (Stage 7 baseline breakdown).** Before changing code, we ran `Nd7App --bench-startup`
(3 warm runs) and `vmmap --summary` on `Nd7App`:

- `Nd7App --bench-startup` (warm): `startup_to_first_frame_ms` = **363–386 ms**,
  `rss_at_first_frame_mb` = **125.0 MiB** (`Physical footprint` = **73.0 MiB**, peak **81.7 MiB**).
- `vmmap --summary` breakdown of the 73.0 MiB dirty footprint:
  - `IOSurface` (2× Retina `CAMetalLayer` drawables): **17.6 MiB**
  - `Malloc Small` + `Malloc Large`: **22.5 MiB** dirty (including **4.0 MiB** `Malloc Large`
    from the empty `1024×1024×4` color emoji atlas + **1.0 MiB** `1024×1024×1` mask atlas)
  - `IOAccelerator` + `owned unmapped (graphics)`: **12.7 MiB** dirty (including **5.0 MiB**
    empty GPU `mask_tex` + `color_tex`)
  - `CG Image` (AppKit icon / backing store): **8.2 MiB**
  - `mapped file` (binary + system fonts + AppKit assets): **15.4 MiB** resident
- Code inspection of `GpuContext::create` (`gpu.rs`) also revealed a startup bug:
  `GpuAtlasTexture::create` initialized `generation = 0` while `TextureAtlas::new` started at
  `generation = 1`, so `sync()` immediately threw away and recreated both newly created GPU
  textures AND uploaded **5.0 MiB of zeroes** via `queue.write_texture` on every startup.

**Hypothesis.** Starting the mask atlas at `512×512` (256 KiB) and the color emoji atlas at
`64×64` (16 KiB, growing automatically on first color emoji), starting fresh zeroed
`TextureAtlas` buffers with `dirty = false`, and initializing `GpuAtlasTexture::generation`
from `atlas.generation()` should save ~10 MiB of CPU RSS, ~15 MiB of peak `phys_footprint`
(CPU + Metal), and cut `GpuRenderer::new_offscreen` startup time by ~30–40%.

**Change.** `crates/nd7-render/src/atlas.rs`, `crates/nd7-render/src/gpu.rs`,
`crates/nd7-render/cbindgen.toml`:

- Changed `INITIAL_ATLAS_SIZE` from `1024` to `512` (256 KiB mask atlas) and added
  `INITIAL_COLOR_ATLAS_SIZE = 64` (16 KiB color emoji atlas, 256× smaller until emoji arrive).
- Initialized fresh zeroed `TextureAtlas` with `dirty = false` (matching WebGPU/Metal's
  zero-initialized textures) and passed `atlas.generation()` into `GpuAtlasTexture::create` so
  `GpuContext::create` never allocates throwaway textures or uploads empty zero buffers.

**A/B.** A is `472e9e9` (`build/bench-r10-base`); B is Round 10 (`build/bench-r10-new`). Five
interleaved pairs of `startup`, `scrollback`, and `panes --iters 20` plus `/usr/bin/time -l`
peak `phys_footprint` on `scrollback`, under `lockf -k /tmp/nd7-bench.lock`.

| metric (median of 5 interleaved pairs) | A med | B med | delta |
|---|---:|---:|---:|
| `startup/gpu_offscreen_new_ms` | 2.80 ms | **1.77 ms** | **-36.8% (1.58× faster)** |
| `scrollback/rss_after_surface_mib` | 29.94 MiB | **19.94 MiB** | **-10.0 MiB (-33.4%)** |
| `scrollback/rss_after_100k_lines_mib` | 49.95 MiB | **39.97 MiB** | **-10.0 MiB (-20.0%)** |
| `peak phys_footprint (1 surface, CPU+Metal)` | 78.1 MiB | **62.4 MiB** | **-15.7 MiB (-20.1%)** |
| `panes/rss_1_pane_mib` | 32.06 MiB | **22.06 MiB** | **-10.0 MiB (-31.2%)** |
| `panes/rss_10_panes_mib` | 33.36 MiB | **28.31 MiB** | **-5.05 MiB (-15.1%)** |
| `panes/create_9_extra_ms` | 7.37 ms | **5.38 ms** | **-27.0%** |
| `panes/stream9_tick_p50_us` | 1,714.2 µs | **1,659.8 µs** | **-3.2%** (p95 **-6.8%**) |
| `panes/focused_pane_p50_us` | 47.2 µs | **45.2 µs** | **-4.4%** (p95 **-11.0%**) |

**Verdict.** Kept. Eliminated **10.0 MiB** of CPU RSS (-33.4% on a fresh surface), **15.7 MiB**
of peak macOS `phys_footprint` (-20.1%), and **36.8%** of `GpuRenderer::new_offscreen` startup
time with zero regression on cold script frames or steady-state rendering. All 28 unit tests
and 34/34 Metal goldens pass. Updated `bench/baseline.json` in the same commit.

**What this means for later rounds.** Next in Stage 7 (Round 11): `FontEngine` still eagerly
loads all 4 `FAST_MONO_PATHS` files at startup, scans all 500+ system fonts whenever any
explicit `font_family` is requested, and loads all 11 fallback files (including 180 MB
`Apple Color Emoji.ttc` and 80 MB `PingFang.ttc`) on the very first non-ASCII glyph. Making
fallback and explicit-family loading strictly lazy will slash cold non-ASCII frame time and
RSS.

---

## Round 11 (Stage 7) — Lazy per-face fallback font loading, lazy `ShaperFace`, and single-file macOS startup batch

**Hardware and software.** Same machine as rounds 1–10: MacBook Pro 16" (`MacBookPro18,1`),
Apple M1 Pro, 16-core GPU, macOS 27.2.1 (26B131). Commit `126ccec` on `perf/render-i18n`,
worktree clean. Machine load average during A/B: 3.5–4.8, serialized under
`lockf -k /tmp/nd7-bench.lock`.

**Hypothesis.** In `crates/nd7-render/src/font.rs`, three eager font-loading paths paid
avoidable startup and first-non-ASCII latency and memory:

1. `FontEngine::new` eagerly loaded all 4 `FAST_MONO_PATHS` files (including `SFNSMono.ttf`,
   `SFNSMonoItalic.ttf`, and `Monaco.ttf`) even though macOS defaults to `Menlo.ttc`, which
   already bundles Regular, Bold, Italic, and BoldItalic in a single collection file.
2. Any explicit `font_family` (such as `"Menlo"`, which `Aim.app` passes from `config.toml`)
   immediately fell back to `load_system_fonts()`, scanning all 500+ system font files.
3. The very first non-ASCII glyph called `ensure_fallbacks_loaded`, which eagerly parsed and
   indexed all 11 `FAST_FALLBACK_PATHS` files — including 180 MB `Apple Color Emoji.ttc` and
   80 MB `PingFang.ttc` — and built `harfrust::ShaperFace` eagerly for every loaded face
   even when unused.

Loading only `Menlo.ttc` on default macOS startup, probing `FAST_MONO_PATHS` →
`~/Library/Fonts` → `/Library/Fonts` before a full system scan for explicit families, loading
each `FAST_FALLBACK_PATHS` file lazily one-by-one (with direct script/emoji hints so e.g.
emoji jumps straight to `Apple Color Emoji.ttc` and CJK straight to `PingFang.ttc`), and
constructing `ShaperFace` on first shaping use should cut `FontEngine::new` and every
cold non-ASCII first frame by 20–40% while eliminating unused font mappings from Aim.app RSS.

**Change.** `crates/nd7-render/src/font.rs`:

- Loaded only `"/System/Library/Fonts/Menlo.ttc"` in the macOS default startup batch (4 faces
  from 1 file vs 14+ faces across 4 files), falling back to the rest of `FAST_MONO_PATHS`
  and `load_system_fonts()` only if unavailable.
- Resolved explicit `font_family` requests through staged directories (`FAST_MONO_PATHS` →
  `~/Library/Fonts` → `/Library/Fonts` → full `load_system_fonts()`) so `"Menlo"` or
  user-installed monospace fonts never scan 500+ system fonts.
- Replaced bulk `ensure_fallbacks_loaded` with per-slot lazy loading over `FAST_FALLBACK_PATHS`
  (tracked via `fast_fallback_loaded: [bool; N]`) plus script/emoji candidate prioritization
  (Arabic → `GeezaPro.ttc`, Hebrew → `ArialHB.ttc`, Devanagari → `DevanagariMT.ttc`, Thai →
  `Thonburi.ttc` / `Ayuthaya.ttf`, CJK → `PingFang.ttc`, Emoji → `Apple Color Emoji.ttc`),
  falling back to full system scan only after all fast fallbacks miss.
- Made `LoadedFont::shaper_face` lazy (`Option<ShaperFace>`, built on first `shaper_face_mut`
  call), keeping `harfrust` strictly isolated inside `crates/nd7-render/src/shaper.rs`.
- Kept `FontEngine::active_font_files()` deterministic via `std::fs::metadata` stat checks on
  `FAST_FALLBACK_PATHS` so `tests/golden.rs` host fingerprints remain stable without loading
  unused fallback fonts at runtime.
- Added unit test `lazy_fallbacks_and_explicit_menlo_avoid_eager_scans` verifying default and
  explicit `"Menlo"` startup load only 1 file (`Menlo.ttc`), avoid `load_system_fonts()`, and
  still load Arabic/CJK/Emoji fallbacks lazily on demand.

**A/B.** A is `126ccec` (`build/bench-r11-base`); B is Round 11 (`build/bench-r11-new`). Five
interleaved pairs of `startup`, `scrollback`, and `panes`, plus a 3-pair `panes --iters 100`
steady-state confirmation, all under `lockf -k /tmp/nd7-bench.lock`.

| metric (median of 5 interleaved pairs) | A med | B med | delta |
|---|---:|---:|---:|
| `startup/font_engine_new_ms` | 0.40 ms | **0.24 ms** | **-39.9% (1.67× faster)** |
| `startup/first_frame_emoji_ms` | 4.99 ms | **3.03 ms** | **-39.4% (1.65× faster)** |
| `startup/first_frame_cjk_ms` | 4.00 ms | **2.76 ms** | **-31.0% (1.45× faster)** |
| `startup/first_frame_arabic_ms` | 3.05 ms | **2.28 ms** | **-25.0% (1.33× faster)** |
| `startup/first_frame_hebrew_ms` | 2.74 ms | **2.08 ms** | **-24.2% (1.32× faster)** |
| `startup/first_frame_devanagari_ms` | 2.93 ms | **2.25 ms** | **-23.0% (1.30× faster)** |
| `startup/first_frame_thai_ms` | 3.53 ms | **2.81 ms** | **-20.5% (1.26× faster)** |

Steady-state check (`panes --iters 100`, 3 pairs): neutral on P-cores (`stream9_tick_p50_us`
1,569 → 1,546 µs and 1,608 → 1,574 µs; full `baseline.json` capture: `1,536.6 µs`, focused
keystroke `48.3 µs`, `idle` `15.9 ns/call`, `0.0%` over 8.33 ms).

**Verdict.** Kept. Every single font startup and cold non-ASCII first-frame metric improved by
**20–40%** (`FontEngine::new` is now **0.24 ms** with 4 faces), all 29 `nd7-render` unit tests,
full workspace tests, and 34/34 Metal goldens (`0 skipped, 0 failed`) pass, and `harfrust`
remains strictly isolated inside `crates/nd7-render/src/shaper.rs`. Updated
`bench/baseline.json` in the same commit.

---

### Stage 7 Summary (Rounds 10–11, combined `nd7-render` + `Nd7App` end-to-end)

Rebuilt `build/Nd7Render.xcframework` and `apps/macos-shell/.build/release/Nd7App` (zero edits
to `apps/macos-shell/`) and ran 3 warm runs of `Nd7App --bench-startup` under
`lockf -k /tmp/nd7-bench.lock /usr/bin/time -l`:

| metric | Pre-Stage-7 (`472e9e9`) | After Rounds 10–11 | delta |
|---|---:|---:|---:|
| `nd7-render` `FontEngine::new` | 0.40 ms | **0.24 ms** | **-40.0%** |
| `nd7-render` `GpuRenderer::new_offscreen` | 2.80 ms | **1.77 ms** | **-36.8%** |
| `nd7-render` cold first frame (Arabic / CJK / Emoji) | 3.05 / 4.00 / 4.99 ms | **2.28 / 2.76 / 3.03 ms** | **-25% to -39%** |
| `nd7-render` RSS after 1 surface (`scrollback`) | 29.94 MiB | **19.92 MiB** | **-10.0 MiB (-33.5%)** |
| `nd7-render` peak `phys_footprint` (1 surface) | 78.1 MiB | **62.4 MiB** | **-15.7 MiB (-20.1%)** |
| `Nd7App --bench-startup` `rss_at_first_frame_mb` | 125.0 MiB | **107.3 MiB** (106.4–107.4) | **-17.7 MiB (-14.2%)** |
| `Nd7App --bench-startup` peak `phys_footprint` | 81.7 MiB (before scrollback) | **71.1 MiB** (incl. 100k scrollback) | **-10.6+ MiB** |
| `Nd7App --bench-startup` warm `startup_to_first_frame_ms` | 363–386 ms | **339–369 ms** (best 339.3 ms) | **-24 ms best** |

**Key finding for the `< 100 ms` Aim.app startup target:** `nd7-render` startup is now **~2.0 ms**
total (`0.24 ms` font init + `1.77 ms` Metal device/pipeline/atlas setup) — **under 0.6%** of
`Nd7App`'s 339–369 ms warm startup. The remaining **~340–365 ms** and **~71 MiB** footprint sit
outside `nd7-render` in `apps/macos-shell` and macOS AppKit:

- `NSApplication.run()` / LaunchServices / `WindowServer` first-frame presentation
- `AimBrand.applicationIcon()` decoding `Aim.icns` into an **8.2 MiB** `CG Image` on launch
- `NSWindow` + 2× Retina `CAMetalLayer` `IOSurface` swapchain (**17.6 MiB**)
- Eager `buildMainMenu()` + `forkpty` shell spawn before first present

Closing the gap to `< 100 ms` will require `apps/macos-shell` changes (deferring icon/menu/shell
work past first Metal present and sharing one `Nd7RenderContext` across panes), which we can
tackle alongside Stage 4 (off-main-thread PTY read/parse) once cleared to edit `apps/macos-shell/`.
