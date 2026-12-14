# nd7 Architecture

`nd7` is evolving from a hook-based audit recorder and macOS kernel sandbox into a security-hardened terminal and multiplexer whose panes are sandboxed and audited by default. Every layer is designed to keep trust boundaries explicit and the hot paths fast.

## System overview

```mermaid
flowchart TB
    subgraph Client["Native Client (macOS — apps/macos/)"]
        AppKit["Swift / AppKit Shell<br/>TerminalView (CAMetalLayer) + Menu"]
        LocalPty["Local PTY (Spike S2 MVP)<br/>openpty + posix_spawn (/bin/zsh -l)"]
    end

    subgraph Render["crates/nd7-render (Rust staticlib + C ABI)"]
        FFI["Opaque C ABI (ffi.rs + cbindgen)<br/>Nd7Render.xcframework"]
        Surface["Surface Orchestrator<br/>input, selection, policy callbacks"]
        Fonts["FontEngine<br/>swash + fontdb + lazy mmap"]
        Atlas["GlyphAtlas<br/>R8Unorm mask + Rgba8 color emoji"]
        Scene["Scene Builder<br/>run-merged rects + glyph quads"]
        GPU["wgpu Renderer<br/>Metal (macOS) / Vulkan (Linux)"]
    end

    subgraph CoreVT["libnd7term (external repo — nd7term)"]
        VT["Headless VT Core (#![forbid(unsafe_code)])<br/>Terminal, RenderState, Input, Selection, Snapshot"]
    end

    subgraph Security["nd7-core (root crate: nd7 + nd7-exec)"]
        Recorder["nd7 record / verify<br/>blocking std I/O + BLAKE3 chain"]
        Vault["nd7 enroll / ship<br/>zstd + ChaCha20-Poly1305 + Ed25519"]
        Sandbox["nd7 run + nd7-exec<br/>Seatbelt floor + trampoline + live allow/deny"]
        Brokers["Brokers<br/>ssh-agent proxy, open broker, GPG stand-in"]
    end

    subgraph Next["Multiplexer Daemon (Next: F1–F6)"]
        Daemon["nd7d (tokio)<br/>sessions → windows → blocks + per-block sandboxes"]
        Proto["crates/nd7-proto<br/>blocking Unix socket client + JSON Schema"]
        MCP["nd7 mcp (F6)<br/>interactive permission requests"]
    end

    AppKit -->|C ABI| FFI --> Surface
    AppKit -.->|MVP local mode| LocalPty
    AppKit -.->|F5 attach| Daemon
    Surface --> VT
    Surface --> Fonts --> Atlas
    Surface --> Scene --> GPU
    Daemon --> VT
    Daemon --> Sandbox
    Daemon --> Brokers
    Daemon --> Recorder
    Proto --> Daemon
    MCP --> Proto
    Recorder --> Vault
```

### Repository & workspace layout

`nd7-core` is a Cargo workspace (`resolver = "3"`, `default-members = ["."]`) paired with one external pure-Rust VT repository (`libnd7term`, ADR-0010):

| Location | Crate / Artifact | Role | Runtime / Dependencies |
| --- | --- | --- | --- |
| `.` (`src/`) | `nd7_core` (`nd7`, `nd7-exec`) | Hook recorder, BLAKE3 audit log, vault shipper, Seatbelt sandbox, trampoline, brokers | Plain blocking `std` I/O; **no async runtime** (ADR-0003) |
| `crates/nd7-render/` | `nd7_render` (`staticlib` + `rlib`) | GPU terminal renderer, portable font/shaper stack, opaque `cbindgen` C ABI | `nd7term`, `wgpu`, `swash`, `fontdb`, `memmap2`, `pollster`; never linked into `nd7d` |
| `apps/macos/` | `Nd7Terminal` (SwiftPM) | Native macOS Swift/AppKit shell hosting `CAMetalLayer` + `Nd7Render.xcframework` | Swift 6 / AppKit / Metal; zero Zig or `libghostty` |
| `scripts/build-macos-xcframework.sh` | `build/Nd7Render.xcframework` | Builds `libnd7_render.a` (`arm64` or `--universal`) + headers + `module.modulemap` | `cargo` + `lipo` + `xcodebuild` |
| `../libnd7term` (`github.com/nd7-dev/libnd7term`) | `nd7term` (pinned at `7e4fa6b`) | Headless VT parser, page grid, reflow, `RenderState`, input encoding, selection, snapshots | Zero runtime deps, `#![forbid(unsafe_code)]`, 972/972 tests |
| `crates/nd7-proto/` *(planned, F1/F3)* | `nd7_proto` | Wire types, JSON Schema (`schemars`), blocking Unix-socket client | Blocking `std`; no `tokio` |
| `crates/nd7d/` *(planned, F1–F4, F6)* | `nd7d` | Persistent multiplexer daemon owning PTYs, layouts, per-block sandboxes, principals, audit log | `tokio` confined exclusively to `nd7d` |

---

## 1. Hook Recorder & Tamper-Evident Audit Log (`nd7_core`)

Claude Code and Codex CLI invoke `nd7 record` in exec form (`"command": "nd7", "args": ["record"]`) so no intermediate shell sits between the agent and the recorder (saving ~6 ms per hook and preserving `hook_ppid` as the agent process itself, ADR-0002).

```
  Claude Code / Codex hooks ──stdin JSON──▶ nd7 record (intent:*)
  nd7d server (F4/F6)       ──in-process──▶ SessionLog (server:nd7d)
  Future kernel collector   ──ES/fanotify─▶ SessionLog (effect:*)
                                                  │
                                                  ▼
                                 flock + head sidecar + BLAKE3 chain
                                                  │
                                                  ▼
                   $XDG_STATE_HOME/nd7/sessions/<session_id>/events.ndjson
                                      │                      │
                                      ▼                      ▼
                                 nd7 verify             nd7 ship ──▶ nd7-vault
```

### Hook path invariants (`src/hook/`, `src/session_log.rs`)

1. Stamp invocation facts (`ts` at nanosecond resolution, `host`, `hook_ppid`) before reading stdin.
2. Parse stdin into typed payloads for the modeled events (`SessionStart`, `UserPromptSubmit`, `PreToolUse`, `PostToolUse`, `PostToolUseFailure`, `Stop`, `SessionEnd`) and keep every other event verbatim under `kind: hook` so upstream agent upgrades never cause silent data loss.
3. Acquire an exclusive `flock` on `<session>/lock` to serialize concurrent parallel tool hooks (verified by 16-thread unit tests and a 40-process integration test).
4. Read chain tail `(seq, hash)` from the `head` sidecar (O(1) append; genesis `prev = BLAKE3(session_id)`). If `head` is missing or lags the file tail by exactly one frame due to an interrupted write, repair it from the last frame; refuse any other divergence rather than appending onto a broken chain.
5. Compute BLAKE3 over exact serialized prefix bytes, splice `"hash"` as the final JSON field (`Event::seal`), append in a single `O_APPEND` write, atomically replace `head` via `head.tmp` + `rename`, and exit `0` with no stdout (~5 ms wall time, ADR-0003).
6. Store frame content verbatim (ADR-0006); drop noisy redundant events (`MessageDisplay`, `PostToolBatch`) from default hook registration.

### Verification & Vault Shipping (`src/verify`, `src/ship.rs`, `src/vault/`)

- `nd7 verify <session-id>` walks every frame, verifies byte-level BLAKE3 hashes, dense `seq`, `prev` linkage, and `head` agreement, exiting `1` at the first tamper or corruption. (`nd7 show` / `nd7 sessions` were dropped with M5 in favour of programmatic consumers and the vault viewer.)
- `src/vault/` is pure (no filesystem, network, or clock) so `nd7-vault` shares exact wire types, AAD, and linkage checks.
- `nd7 enroll` generates an Ed25519 machine key, verifies pinned admin keys against the enrolment token fingerprint, and writes `0600` credentials under `$XDG_STATE_HOME/nd7/vault/`.
- `nd7 ship` runs `verify_segment`, compresses with `zstd`, encrypts batches (≤ 8 MiB) with ChaCha20-Poly1305 under a per-session `ChainKey` sealed to admin public keys, signs HTTPS requests with Ed25519, and never exposes plaintext to the vault (ADR-0005, [VAULT.md](VAULT.md)).

### On-disk state layout

```
$XDG_STATE_HOME/nd7/                 (default ~/.local/state/nd7)
├── sessions/<session_id>/
│   ├── events.ndjson                append-only BLAKE3-chained NDJSON frames
│   ├── head                         "<seq> <hash>\n" O(1) tail sidecar
│   ├── lock                         advisory flock target
│   ├── shipped                      "<seq> <hash>\n" last vault-acked frame
│   └── chain.key                    0600, active per-session encryption key
├── vault/                           0600, machine.key, machine.id, server, recipients
├── ssh-agent.log                    brokered ssh-agent request log
└── open.log                         brokered URL-open verdicts

~/.nd7/                              unwritable by any sandboxed session
├── aliases.sh                       shell aliases installed by `nd7 init`
├── sessions/<pid>/                  per-session sandbox directory (record.json, policy.sb, ssh.sock, open.sock)
└── run/                             (F1) mode 0700, holding two mode 0600 sockets
    ├── owner.sock                   owner principal; a confined block's connect() gets EPERM
    └── nd7d.sock                    block principals, authenticated by ND7_TOKEN + descendant pid
```

---

## 2. macOS Kernel Sandbox & Brokers (`nd7 run`, `nd7-exec`)

Because macOS Seatbelt applies a single immutable profile to a process tree and rejects any nested profile change with `EPERM`, `nd7` uses a **floor + single-exit trampoline** architecture (ADR-0007):

- **Floor profile (`Policy::render_floor` in `src/policy.rs`):** applied in `pre_exec` via `sandbox_init_with_parameters` to `claude`, `codex`, or any wrapped program. Allows writes to the project directory, temp dir, `~/.claude`, `~/.codex`, outbound HTTPS (`*:443`), DNS, localhost, `~/.gnupg/S.gpg-agent.extra`, login keychain rewrite, and `open.sock`. Denies reads of `~/.ssh`, `~/.aws`, and `<state>/vault`, and places explicit per-operation write denies last for `~/.nd7`, `<state>`, and agent config files so no grant can override them.
- **Single trampoline exit (`src/bin/nd7-exec.rs`):** the floor allows exactly one `(with no-sandbox)` exec target: `nd7-exec` located beside `nd7` (verified unwritable by group/others). `nd7 hook-prefix` rewrites agent `PreToolUse` Bash calls to `<nd7-exec> -c '<cmd>'`. `nd7-exec` walks its kernel parent-PID chain (`proc_pidinfo`) to locate `~/.nd7/sessions/<pid>/policy.sb`, applies that policy to itself, and execs `/bin/zsh -c`. It accepts no policy path from argv, cwd, or environment and fails closed (exit `126`) on any error.
- **Live policy widening:** `nd7 allow <path>` / `nd7 deny <path>` atomically rewrite `record.json` and `policy.sb`; the next Bash call routed through `nd7-exec` picks up the change without restarting the agent.
- **Brokers (`src/ssh_proxy.rs`, `src/open_proxy.rs`, GPG stand-in in `src/bin/nd7.rs`):**
  - `ssh_proxy`: exposes `<session>/ssh.sock` as `SSH_AUTH_SOCK`, logs every ssh-agent frame, and provides the seam for per-host allowlisting.
  - `open_proxy`: exposes `<session>/open.sock` (reachable from the floor only) behind a `PATH` shim (`nd7 open`) that permits only `https://` and loopback `http://` URLs via `/usr/bin/open` outside the sandbox.
  - GPG stand-in: builds a temporary `GNUPGHOME` symlinking `S.gpg-agent -> ~/.gnupg/S.gpg-agent.extra` (restricted socket blocking key export, loopback pinentry, and agent control; [Spike F](spikes/2026-09-23-F-gpg-agent.md)).

---

## 3. Terminal Core, GPU Renderer & Native Client (`libnd7term`, `nd7-render`, `apps/macos/`)

Per ADR-0009, ADR-0010, and ADR-0011, `nd7` owns its entire terminal and rendering stack in Rust with zero `libghostty` or Zig dependencies:

```
  PTY / nd7d socket bytes
         │
         ▼
  nd7term::Terminal  ──▶  nd7term::RenderState (O(1) dirty diff, ~16 ns when clean)
         │                        │
         │ (Effects: DA,          ▼
         │  OSC 0/2/7/9/52,  Scene::build  ◀──  FontEngine (swash + fontdb + lazy mmap)
         │  sync output)          │                  │
         │                        │                  ▼
         ▼                        ▼             GlyphAtlas (R8Unorm + Rgba8UnormSrgb)
  Nd7Callbacks (policy)     wgpu (Metal)  ◀──────────┘
  • OSC 52 read: denied     • Pass 1: RectInstance (merged bg, selection, decorations, cursor)
  • write_pty: encoded      • Pass 2: GlyphInstance (mask + color emoji)
    key/mouse/paste/focus         │
                                  ▼
                         CAMetalLayer (Swift/AppKit NSView)
```

### `libnd7term` (`nd7term`, external repository pinned at `7e4fa6b`)

- Pure computation (`#![forbid(unsafe_code)]`, zero runtime dependencies): VT/ANSI parser, page-based scrollback grid with reflow, incremental `RenderState`, Kitty/legacy/modifyOtherKeys keyboard encoder, X10/SGR/SGR-Pixels mouse encoder, bracketed paste, focus reporting, `SelectionGesture` state machine, search, plain/HTML/VT formatters, and binary `GHOSTSNP` snapshots.
- Verified at 100% non-kitty parity against Ghostty `libghostty-vt` 1.1.0 (972/972 tests, 0 differential fuzz divergences).
- Consumed identically by `crates/nd7-render` (client terminal replica) and the upcoming `nd7d` server (`block.capture` and `0x04` attach snapshots).

### `crates/nd7-render` (ADR-0011, [Spike S2](spikes/2026-12-14-S2-rendering.md))

- **GPU pipeline (`gpu.rs`, `scene.rs`, `shader.wgsl`):** `wgpu` (`metal` + `wgsl` on macOS attaching directly to `CAMetalLayer*` via `CoreAnimationLayer`; Vulkan on Linux; offscreen `Bgra8UnormSrgb` target for headless CI tests and benchmarks). Renders each dirty frame in one render pass with 2 instanced draw calls (`RectInstance` + `GlyphInstance`), `PresentMode::Fifo`, and `desired_maximum_frame_latency: 1`.
- **Portable font & shaping stack (`font.rs`, `atlas.rs`):** `fontdb` + `swash` + `memmap2`. Loads only primary monospace faces (`SFNSMono` / `Menlo` on macOS, `DejaVu Sans Mono` / `Liberation Mono` on Linux) at startup (~2 ms); emoji (`Apple Color Emoji` `sbix` / `Noto Color Emoji` `CBDT`), symbols, and CJK collections are `mmap`-ed lazily on the first non-ASCII miss (saving ~250 MB RSS and ~1.2 s startup over eager file reads). Printable ASCII uses an O(1) array cache per style (`Regular`, `Bold`, `Italic`, `BoldItalic`); multi-codepoint grapheme clusters shape via `swash::shape`.
- **Opaque C ABI (`ffi.rs`, `build.rs`, `cbindgen.toml`):** exposes an opaque `Nd7Surface*` handle, `#[repr(C)]` enums (`prefix_with_name = true`) for unambiguous Swift import, and synchronous policy callbacks (`write_pty`, `title_changed`, `pwd_changed`, `bell`, `desktop_notification`, `clipboard_write`, `clipboard_read`, `render_hold`, `progress_report`, `resize_request`). OSC 52 clipboard reads are denied by default (`has_clipboard_read() == false`). `build.rs` generates `include/nd7_render.h` and `include/module.modulemap`; `scripts/build-macos-xcframework.sh` packages `build/Nd7Render.xcframework`.
- **Measured performance (Apple M1 Pro, 2× Retina):** 0.455 ms p50 end-to-end keystroke-to-present latency (p95 1.69 ms, p99 5.49 ms), 1.54 ms total 80×24 256-color SGR frame, 2.05 ms packed 200×62 (12,400-cell) truecolor frame, 182.7 ms warm startup, 75.4 MB RSS, 7.0 MB final Swift executable.

### Native macOS Client (`apps/macos/`, SwiftPM)

- `TerminalView` (`NSView` backed by `CAMetalLayer`) owns one `Nd7Surface*` on the main thread, coalesces burst PTY output while presenting idle keystrokes immediately, and translates AppKit keyboard/mouse/scroll/resize/focus/copy/paste/font-zoom events into C ABI calls.
- `PtyProcess` spawns `/bin/zsh -l` using `openpty` + `posix_spawn` (`POSIX_SPAWN_SETSID` + controlling TTY open) for thread-safety in multi-threaded AppKit/Metal processes, streaming output via `DispatchSourceRead`.
- In F5, `TerminalView` will plug into `nd7d`'s data-plane socket (`0x01`/`0x02`/`0x03`/`0x04`) while adding the session sidebar, tabs, tiled split trees, and per-pane sandbox badges.

---

## 4. Multiplexer Roadmap Architecture (Next: F1–F6)

Detailed in [docs/rex/first-five.md](rex/first-five.md):

- **F1 (`nd7d` + `nd7-proto`):** persistent daemon on `~/.nd7/run/owner.sock` and `~/.nd7/run/nd7d.sock` owning PTYs, typed UUIDv7 `session → window → tiled split tree → block` state, `libnd7term` server-side terminal state (`block.capture`, `0x04` attach replay), length-prefixed JSON control plane (`help.all` JSON Schema), and a binary data plane joined by a `data.attach` frame on a second connection to the same socket (ADR-0012).
- **F2 (Per-block Seatbelt sandbox):** every block spawns under `(allow default)` plus a deny on connecting to `~/.nd7/run/owner.sock` and a deny on writes under `~/.nd7` (ADR-0013). The per-block floor (`Policy::render_floor()`), its own `~/.nd7/sessions/<pid>/`, per-block `ssh.sock` and `open.sock`, and live `nd7 allow`/`deny --block <id>` wait until the sandbox tightens.
- **F3 (Agent & human CLI):** `nd7 new|ls|spawn|split|send|send-key|capture|wait|kill|events|api|server|grant` over blocking `nd7-proto`.
- **F4 (Scoped principals & server audit):** the socket a client reaches separates owner principals (`owner.sock`, which the kernel keeps confined processes out of) from block principals (`nd7d.sock`, presenting `ND7_TOKEN` and a pid descending from the block's root), both checked against `getpeereid` for the daemon's own UID (ADR-0012); enforces creator ownership, capability grants, no-widening spawn invariant, and hash-chained `server:nd7d` audit frames.
- **F5 (macOS attach client):** wires `apps/macos/` + `nd7-render` into `nd7d` with session sidebar, tabs, splits, live layout updates, reattach snapshots, and sandbox badges.
- **F6 (Interactive permission requests):** built-in `nd7 mcp` stdio server allowing sandboxed agents to request scoped (`once`, `ttl`, `session`) access surfaced via native macOS Notifications, the F5 app, and CLI, recorded in the BLAKE3 audit chain.
