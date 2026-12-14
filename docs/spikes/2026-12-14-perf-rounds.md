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
