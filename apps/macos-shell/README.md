# Aim — macOS App (`apps/macos-shell`)

**Aim** (*Agent Interface Multiplexer*, `aim.nd7.dev`, by ND7) is the native macOS 26 (Liquid Glass) terminal & workspace shell backed by `nd7-render`: collapsible sidebar, multi-pane split tree with draggable dividers, pane headers with two-state sandbox badge, floating `⌘K` switcher, 43 built-in themes (Aim Dark, Aim Light, and all 41 Rex themes), Settings window, and live-reloading `~/.config/aim/config.toml`.

## Prerequisites

- macOS 26 or later (deployment target `.macOS(.v26)`, native Liquid Glass)
- Swift 6.2 toolchain (Xcode 26+)
- The compiled `Nd7Render.xcframework` at `build/Nd7Render.xcframework`

Before building or testing `apps/macos-shell` for the first time (or after updating `crates/nd7-render`), build the XCFramework from the repository root:

```sh
./scripts/build-macos-xcframework.sh
```

## Build `Aim.app`, test, and run

Build the signed macOS app bundle (`build/Aim.app` with `Info.plist`, `Aim.icns`, and bundled resources):

```sh
./scripts/build-aim-app.sh
open build/Aim.app
```

Or build, test, and run directly via SwiftPM (sets `NSApp.applicationIconImage` from bundled `Aim.icns` so the Dock icon still shows Aim):

```sh
swift build --package-path apps/macos-shell
swift test --package-path apps/macos-shell
swift run --package-path apps/macos-shell Nd7App
```

## Configuration (`~/.config/aim/config.toml`)

Aim resolves its TOML configuration file in strict precedence order:

1. `--config <path>` (or `--config=<path>`) CLI flag
2. `AIM_CONFIG` environment variable
3. `$XDG_CONFIG_HOME/aim/config.toml` (when `XDG_CONFIG_HOME` is set and non-empty)
4. `~/.config/aim/config.toml` (default)

- **Missing file:** Aim starts cleanly with sensible defaults (`Aim Dark`: `#0D0E10` / `#F2F2EE` / `#24A148`).
- **First-time template:** Pressing `⌘,` (`Aim → Settings…`) or `⇧⌘,` (`Aim → Open Config File…`) creates `~/.config/aim/config.toml` with a commented template documenting every option (`[font]`, `[colors]`, `[window]`, `[terminal]`, `[keybindings]`) if it does not yet exist.
- **Live reload:** Aim watches the config file's parent directory (supporting atomic save-and-rename from Vim/Neovim/Zed) and applies changes live after ~100 ms, or immediately via `⇧⌘R` (`Aim → Reload Config`). Unknown keys and syntax errors log non-fatal warnings and preserve the previous valid configuration.

## Benchmark modes

The internal SwiftPM executable target (`Nd7App`) keeps the end-to-end macOS benchmark modes and JSON schema intact for `perf-i18n`, driving the unified `Nd7RenderSurface` + `PtyProcess` stack directly. Wrap benchmark invocations in `lockf -k /tmp/nd7-bench.lock` so only one benchmark runs at a time, sharing `bench/baseline.json` and `make bench` with the renderer worker:

```sh
swift build -c release --package-path apps/macos-shell
BIN="$(swift build -c release --package-path apps/macos-shell --show-bin-path)/Nd7App"

lockf -k /tmp/nd7-bench.lock "$BIN" --bench-latency 200
lockf -k /tmp/nd7-bench.lock "$BIN" --bench-scroll /path/to/fixture.txt
lockf -k /tmp/nd7-bench.lock "$BIN" --bench-startup
```

## Module layout

- `Nd7TerminalSurface` — Plain Swift terminal surface contract (`TerminalSurface`, `TerminalSurfaceDelegate`, `TerminalSurfaceFactory`), `Nd7RenderSurface` over `CNd7Render` (Metal layer, display-link render pacing, keyboard/mouse/clipboard, `NSTextInputClient` with cursor-rect IME anchoring, OSC palette & DECSCUSR cursor updates). This is the only target that imports `CNd7Render`.
- `Nd7CoreModel` — Workspace model (`Session`, `Window`, `Block`, pure `SplitNode` tree and geometry), `AuditEntry`, `Nd7Backend` protocol, `LocalNd7Backend` (`PtyProcess` + busy detection), zero-dependency `TomlParser`, `AimConfig`, and `AimConfigWatcher`.
- `Nd7Shell` — AppKit + SwiftUI chrome: `MainWindowController`, `SidebarView`, `PaneLayoutView`, `PaneHeaderView` / `PaneCardView`, `WindowSwitcherView`, `SettingsWindowController`, `AppTheme`, `AppSettings`, `AimBrand`, `TerminalPaneController`, `PaneRegistry`, and `MainMenu`. Never imports `CNd7Render`.
- `Nd7App` — Executable entry point wiring `Nd7RenderSurfaceFactory`, `LocalNd7Backend`, `AimConfig`, `MainWindowController`, and benchmark modes.
- `Nd7ShellTests` — Swift Testing suite covering identifiers, split geometry, sandbox paths, TOML/config parsing & live watching, backend & PTY data plane, render pacing, text input / IME cursor anchoring, pane headers, theming & settings, shortcuts, and `⌘K` fuzzy matching.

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
| `⌘+` / `⌘-` / `⌘0` | Bigger / smaller / reset terminal font size |
| `⌘,` | Open Settings (creates default `config.toml` template if missing) |
| `⇧⌘,` | Open `config.toml` in default editor |
| `⇧⌘R` | Reload `config.toml` immediately |
| `⌃⌘F` | Enter / exit full screen |
| `⌘C` / `⌘V` / `⌘A` | Copy, paste, select all in focused terminal |
| `⌘Q` | Quit Aim |

## Known renderer ABI requests

- **Terminal background translucency:** `nd7-render` currently exposes no background alpha or translucency setting in `Nd7SurfaceConfig`, so `Nd7RenderSurface` configures `metalLayer.isOpaque = true`. `[window] opacity` in `config.toml` is parsed and preserved ready for when `nd7-render` adds background translucency to its C ABI.
- **Sandbox state:** `LocalNd7Backend` runs plain local shells without `nd7d`, so `isSandboxed` returns `false` and panes display the amber `unsandboxed (--no-sandbox)` badge. Once the `nd7d` client replaces `LocalNd7Backend`, sandboxed sessions will report `true` and show `allow-all (sandboxed)`.
