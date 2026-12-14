# nd7 macOS Shell (`apps/macos-shell`)

Native macOS 26 (Liquid Glass) shell for ND7: collapsible sidebar, multi-pane split tree with draggable dividers, pane headers with two-state sandbox badge, floating `⌘K` switcher, and live local terminal panes backed by `nd7-render`.

## Prerequisites

- macOS 26 or later (deployment target `.macOS(.v26)`, native Liquid Glass)
- Swift 6.2 toolchain (Xcode 26+)
- The compiled `Nd7Render.xcframework` at `build/Nd7Render.xcframework`

Before building or testing `apps/macos-shell` for the first time (or after updating `crates/nd7-render`), build the XCFramework from the repository root:

```sh
./scripts/build-macos-xcframework.sh
```

## Build, test, and run

From `apps/macos-shell/`:

```sh
swift build
swift test
swift run Nd7App
```

Or from the repository root:

```sh
swift build --package-path apps/macos-shell
swift test --package-path apps/macos-shell
swift run --package-path apps/macos-shell Nd7App
```

## Benchmark modes

`Nd7App` carries the end-to-end macOS benchmark modes formerly in `apps/macos/` (which is now deleted), driving the unified `Nd7RenderSurface` + `PtyProcess` stack directly and emitting the same human-readable summary plus single JSON line per run. Wrap benchmark invocations in `lockf -k /tmp/nd7-bench.lock` so only one benchmark runs at a time, sharing `bench/baseline.json` and `make bench` with the renderer worker:

```sh
swift build -c release --package-path apps/macos-shell
BIN="$(swift build -c release --package-path apps/macos-shell --show-bin-path)/Nd7App"

lockf -k /tmp/nd7-bench.lock "$BIN" --bench-latency 200
lockf -k /tmp/nd7-bench.lock "$BIN" --bench-scroll /path/to/fixture.txt
lockf -k /tmp/nd7-bench.lock "$BIN" --bench-startup
```

## Module layout

- `Nd7TerminalSurface` — Plain Swift terminal surface contract (`TerminalSurface`, `TerminalSurfaceDelegate`, `TerminalSurfaceFactory`), `Nd7RenderSurface` over `CNd7Render` (Metal layer, display-link render pacing, keyboard/mouse/clipboard, `NSTextInputClient` with cursor-rect IME anchoring). This is the only target that imports `CNd7Render`.
- `Nd7CoreModel` — Workspace model (`Session`, `Window`, `Block`, pure `SplitNode` tree and geometry), `AuditEntry`, `Nd7Backend` protocol, and `LocalNd7Backend` backed by local login-shell PTYs (`PtyProcess`) with activity detection.
- `Nd7Shell` — AppKit + SwiftUI chrome: `MainWindowController`, `SidebarView`, `PaneLayoutView`, `PaneHeaderView` / `PaneCardView`, `WindowSwitcherView`, `TerminalPaneController`, `PaneRegistry`, and `MainMenu`. Never imports `CNd7Render`.
- `Nd7App` — Executable entry point that wires `Nd7RenderSurfaceFactory` and `LocalNd7Backend` into `MainWindowController`.
- `Nd7ShellTests` — Swift Testing suite covering identifiers, split geometry, sandbox paths, backend & PTY data plane, render pacing, text input / IME cursor anchoring, pane headers, shortcuts, and `⌘K` fuzzy matching.

## Keyboard shortcuts

| Shortcut | Action |
| --- | --- |
| `⌘T` | New window in current session |
| `⇧⌘N` | New session |
| `⌘D` | Split focused pane right |
| `⇧⌘D` | Split focused pane down |
| `⌘W` | Close focused pane (closes window/session if last; quits app on last window) |
| `⌥⌘←` / `→` / `↑` / `↓` | Move focus to neighboring pane |
| `⇧⌘↩` | Toggle pane zoom |
| `⌘K` | Toggle floating window switcher |
| `⌃⌘S` | Toggle sidebar |
| `⌘C` / `⌘V` / `⌘A` | Copy, paste, select all in focused terminal |
| `⌘Q` | Quit |

## Known renderer ABI requests

- **Terminal background translucency:** `nd7-render` currently exposes no background alpha or translucency setting in `Nd7SurfaceConfig`, so `Nd7RenderSurface` configures `metalLayer.isOpaque = true`. Letting the desktop wallpaper show through the terminal surface (as in the Rex design reference) waits on `nd7-render` adding background translucency support to its C ABI.
- **Sandbox state:** `LocalNd7Backend` runs plain local shells without `nd7d`, so `isSandboxed` returns `false` and panes display the amber `unsandboxed (--no-sandbox)` badge. Once the `nd7d` client replaces `LocalNd7Backend`, sandboxed sessions will report `true` and show `allow-all (sandboxed)`.
