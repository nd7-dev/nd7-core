# First Five Features Specification

Status: **accepted scope** (ADR-0008, updated by [ADR-0009](../DECISIONS.md), [ADR-0010](../DECISIONS.md), and [ADR-0011](../DECISIONS.md)); Spikes S1 (`libnd7term` @ `7e4fa6b`) and S2 (`nd7-render` + `apps/macos/` local MVP) are **complete**; `nd7d` wire-protocol choices below remain **proposed** until Spike S3 and F1 settle them.

Platform: **macOS only** for these five features. The server, CLI, sandbox, audit, `libnd7term`, and `nd7-render` are built in Rust; the macOS attach client (F5) is a native Swift/AppKit shell we write, hosting `nd7-render` (ADR-0009, superseding ADR-0008's client clause). We do not use `libghostty` or Zig anywhere in our stack.

## 1. Summary

These five features form one vertical slice: a persistent terminal multiplexer whose panes are sandboxed and audited by default, which coding agents can script safely and humans can attach to natively.

1. **F1 — Persistent server with sessions, windows, and blocks:** background daemon owning PTYs, tiled split layouts, immutable IDs, and a self-describing JSON API.
2. **F2 — Every block runs in a sandbox:** per-block Seatbelt floor + `nd7-exec` trampoline, per-block `ssh-agent` and `open` brokers, and live `nd7 allow`/`deny` widening.
3. **F3 — CLI for scripting and agents:** Rex-style CLI (`new`, `ls`, `spawn`, `split`, `send`, `send-key`, `capture`, `wait`, `kill`, `events`, `api`, `server`, `grant`) with deterministic target resolution and `--json`.
4. **F4 — Scoped permissions per block, with audit:** owner vs. tokenised block principals, capability classes, creator ownership, no-widening spawn invariant, and a hash-chained server audit log.
5. **F5 — Native macOS attach client (Swift/AppKit shell + `nd7-render`, on `libnd7term`):** sidebar, tabs, splits, live updates, reattachable screens, and per-pane sandbox badges.

**Deferred to the next five:**
- Program status protocol (OSC 7501) and activity notifications.
- Session restore across server restarts and sandbox-aware program resume (OSC 7577).
- Sandboxed Lua configuration and scripting (`init.lua`, `do`, key modes).
- Remote hosts over `ssh://` and remote forwarding/copying.
- Copy mode, Find, command palette beyond the session switcher, floating panes, and quick terminal.
- Linux server (Landlock + seccomp-bpf + namespaces + cgroups v2).

## 2. Terminology

The word "session" now has three distinct meanings across `nd7`; this spec uses distinct terms:

- **Multiplexer session** (or simply **session**): Rex's concept — a named group of windows (tabs) owned by the multiplexer server.
- **Sandbox directory**: today's `~/.nd7/sessions/<pid>/`, holding `record.json` and `policy.sb`, which `nd7-exec` discovers by walking parent pids. The on-disk path stays as is for now; renaming it is a later refactor.
- **Agent session log**: a flight-recorder log under `$XDG_STATE_HOME/nd7/sessions/<session_id>/`, keyed by the agent's (or server's) log session ID.

**Window** (tab), **block** (pane), **layout**, and **split** keep their Rex meanings; see [README.md](README.md).

## 3. Architecture overview (proposed)

### Daemon and socket (proposed)

- A new long-running binary, **`nd7d`** (per [ADR-0004](../DECISIONS.md), long-running programs get their own names rather than subcommands of `nd7`).
- `nd7d` owns all PTYs and runs unsandboxed as the user.
- It listens on `~/.nd7/run/nd7d.sock`. `~/.nd7/run/` is mode `0700` and `nd7d.sock` is mode `0600`. The path stays comfortably under macOS's 104-byte Unix socket path limit.
- `nd7 server start|stop|status` manages `nd7d`. Other client commands autostart `nd7d` when the socket is not listening.

### Cargo workspace (partially landed — ADR-0010, ADR-0011)

- Keep the existing root crate (`nd7-core` library + `nd7` + `nd7-exec`) intact as `default-members = ["."]`.
- **Done:** Consume `libnd7term` via the external `nd7term` crate pinned to `https://github.com/nd7-dev/libnd7term` rev `7e4fa6b` (ADR-0010); headless VT terminal core in Rust (no I/O, no GPU, no fonts).
- **Done:** `crates/nd7-render`: GPU renderer (`wgpu`) and portable font stack (`swash` + `fontdb` + lazy `mmap`) over `libnd7term`, exposing an opaque `cbindgen` C ABI (ADR-0011); never linked into `nd7d`. See [libnd7term.md](libnd7term.md).
- **Done (MVP):** `apps/macos/` (SwiftPM, `Nd7Terminal`) linking `build/Nd7Render.xcframework` built by `scripts/build-macos-xcframework.sh` (no `libghostty`, no Zig).
- **Next:** Add `crates/nd7-proto`: wire types, JSON Schema generation via `schemars`, and a **blocking** `std::os::unix::net::UnixStream` client. No `tokio`.
- **Next:** Add `crates/nd7d`: the server binary, using `tokio`.
- `nd7 record` and the `nd7` CLI remain synchronous blocking `std` I/O (preserving ADR-0003 on the hook and CLI paths). `tokio` is confined to `nd7d`.

### Wire protocol (proposed)

**Control connection** (over `~/.nd7/run/nd7d.sock`):
- Framing: 4-byte big-endian `u32` length prefix followed by a UTF-8 JSON payload.
- Request: `{"id": <u64>, "method": "<name>", "params": { ... }}`.
- Response: `{"id": <u64>, "result": { ... }}` or `{"id": <u64>, "error": {"code": "<str>", "message": "<str>"}}`.
- Event: `{"seq": <u64>, "event": "<name>", "payload": { ... }}` with a gapless monotonic `seq`.
- Self-describing, Rex-style: `help.all` returns every method's name, description, and input/output JSON Schemas.

**Data connection** (separate connection over `~/.nd7/run/nd7d.sock`):
1. Client calls `data.connect` on the control connection and receives a one-time ticket bound to its principal.
2. Client opens a new socket connection and sends one length-prefixed JSON frame `{"ticket": "<token>"}`.
3. After handshake, frames are length-prefixed binary: 1 type byte + payload:
   - `0x01` — PTY output (server → client)
   - `0x02` — terminal input (client → server)
   - `0x03` — resize (`cols`, `rows`, optional cell pixels; client → server)
   - `0x04` — screen snapshot as VT replay bytes (server → client on attach)

### First method set (proposed)

Rex-like dotted names:

- **Server / discovery:** `server.version`, `server.whoami`, `help.all`
- **Sessions & windows:** `session.create`, `session.list`, `session.view`, `session.destroy`, `session.set_label`, `session.new_window`, `session.new_split`, `session.close_window`, `session.focus_block`, `session.focus_direction`, `session.zoom_block`, `session.resize_pane`, `session.attach`
- **Blocks:** `block.close`, `block.input` (atomic `parts` of `paste` and `key`), `block.capture`, `block.wait`, `block.set_label`, `block.respawn`
- **Data plane:** `data.connect`
- **Sandbox policy:** `policy.allow`, `policy.deny`
- **Capability grants:** `grant.add`, `grant.remove`, `grant.list`

## 4. Feature specifications

### F1. Persistent server with sessions, windows, and blocks

#### What it does
Runs a background `nd7d` server that owns PTYs and organizes them into multiplexer sessions, windows (tabs), and tiled blocks (panes), keeping them alive independent of attached clients.

#### In scope
- **Data model:** `session` → `window` → single tiled layout (binary split tree) → `block`.
- **Immutable IDs:** typed UUIDv7 (`session:<uuid>`, `window:<uuid>`, `block:<uuid>`, `split:<uuid>`), never reused.
- **Labels:** mutable strings up to 128 characters; control characters rejected.
- **Layout revision:** monotonic `revision` counter per session bumped on every structural change.
- **PTY spawning:** each block owns a PTY running either the user's login shell from `passwd` (`-l`) or an explicit argv, with:
  - `TERM=xterm-256color`
  - `ND7_BLOCK=<block_id>`
  - `ND7_SERVER=<socket_path>`
  - `ND7_TOKEN=<per-block token>` (F4)
  - `ND7_SESSION=<block root pid>` (F2)
- **Server-side terminal state:** maintains screen state plus capped scrollback (proposed default: 10,000 lines) so `block.capture` works and newly attached clients receive a `0x04` VT replay snapshot. Provided by `libnd7term` (see [libnd7term.md](libnd7term.md)); needs milestones T0–T3 and T6.
- **Resource limits (proposed defaults):** 64 sessions, 64 windows per session, 64 blocks per window.
- **Self-describing control API** via `help.all`.

#### Out of scope
- Floating layers, undo-close, detached blocks.
- Persisting sessions across `nd7d` restarts (a server restart loses running sessions; restore is deferred).
- Remote listeners (SSH, Tailscale, TCP, pairing).

#### Reuses from `nd7-core`
- `session::home()` (passwd lookup, never `$HOME`) for socket path and login shell lookup.
- Existing `serde` / `serde_json` dependency stack.

#### Acceptance criteria
- `~/.nd7/run/` is created with mode `0700` and `~/.nd7/run/nd7d.sock` with mode `0600`.
- `nd7 api list` prints every method with its schema from `help.all`.
- A session created over the API keeps its processes running after the creating client disconnects, and a subsequent client can `session.view` and `block.capture` it.
- `nd7 server stop` cleanly terminates every block and removes the socket.
- Every generated ID matches `^(session|window|block|split):[0-9a-f-]{36}$`.
- Unit tests cover split-tree insert, close, resize, and swap invariants.
- An integration test drives a real `nd7d` process over a temporary Unix socket.

#### Open questions
- Whether F1 may start against an interim VT engine (such as `alacritty_terminal`) while `libnd7term` reaches T3, or wait directly for `libnd7term`.
- Default scrollback cap (line count vs. byte cap like Rex's ~64 MiB).

---

### F2. Every block runs in a sandbox

#### What it does
Confines every block's process tree under a per-block Seatbelt floor profile using `nd7-core`'s existing floor + `nd7-exec` trampoline, with per-block `ssh-agent` and `open` brokers and live policy widening.

#### In scope
- **Per-block floor:** `nd7d` spawns each block's root process under `Policy::render_floor()` via `sandbox::spawn_with_profile`:
  - `project` = canonical working directory of the block at creation.
  - `exit` = `nd7-exec` beside the binary (verified by `trusted()`).
  - `ssh_agent` and `open_sock` served per block by `nd7d`, bound inside the block's sandbox directory.
- **Per-block sandbox directory:** `~/.nd7/sessions/<block root pid>/` holding `record.json` and `policy.sb`, created immediately after spawn so `nd7-exec`'s existing parent-pid ancestry walk finds it unchanged. The brief window before creation fails closed (`nd7-exec` refuses with exit 126 when no session directory exists). Requires adding a `Session::create_for_pid(root, pid)` variant alongside `Session::create`.
- **Control-socket rule:** both `render_floor()` and `render_policy()` gain one rule: `(allow network-outbound (literal "<nd7d.sock>"))` so tokenised clients inside blocks can talk to `nd7d`.
- **Agent integration inside blocks:**
  - When a block's argv resolves to `claude` or `codex` (`agent_of`), `nd7d` applies `claude_flags` / `codex_flags` (moved from `src/bin/nd7.rs` into `nd7_core`).
  - When `nd7 run <program>` is invoked *inside* a block (`ND7_BLOCK` set and the calling process is already confined), `nd7 run` does not attempt to apply a second Seatbelt profile (which the kernel would refuse with `EPERM`); it execs the program with agent flags only. This keeps `nd7 init`'s shell aliases working seamlessly inside blocks.
- **Live policy widening:**
  - `nd7 allow <path> --block <id>` and `nd7 deny <path> --block <id>` update that block's `record.json` and `policy.sb`.
  - Agent Bash commands routed through `nd7-exec` see the updated policy on the very next command.
  - A plain interactive shell runs directly under the floor and cannot apply a new Seatbelt profile in place; for plain shells, policy changes take effect on `nd7 block respawn <id>` (the honest restart-to-widen fallback recorded in ADR-0007).
- **Unsandboxed blocks:** `--no-sandbox` is accepted only from an owner principal (F4), never from a block token. Unsandboxed status is displayed in the macOS app (F5) and recorded in the audit log (F4).

#### Out of scope
- Hostname-based network filtering and SSH port 22 policy (beyond existing `ssh_proxy`).
- Linux sandboxing (Landlock/seccomp/namespaces).
- Widening in-process `Write`/`Edit`/`apply_patch` tools without restarting the agent process.

#### Reuses from `nd7-core`
- `src/policy.rs` (`Policy`, `render_floor`, `render_policy`).
- `src/sandbox.rs` (`spawn_with_profile`), `src/session.rs` (`Session`, `write_policy_at`, `sessions_root`).
- `src/bin/nd7-exec.rs` (unchanged ancestry walk and trampoline).
- `src/hook_prefix.rs`, `src/agent_config.rs`, `src/ssh_proxy.rs`, `src/ssh_agent.rs`, `src/open_proxy.rs`, and the GPG stand-in helper from `src/bin/nd7.rs`.

#### Acceptance criteria
- Inside a default block, `touch ~/outside` fails with `Operation not permitted` (`EPERM`) while `touch <project>/x` succeeds.
- After `nd7 allow ~/data --block <id>`, a Bash command routed through `nd7-exec` writes under `~/data` immediately; a plain shell in that block writes there only after `nd7 block respawn <id>`.
- Requesting `--no-sandbox` using a block token is refused (exit 5).
- Launching `claude` directly as a block command applies the Claude hook and system-prompt flags.
- Running `nd7 run claude` inside a block succeeds without a nested-profile `EPERM`.
- Per-block `ssh.sock` and `open.sock` work inside a block (with `open.sock` reachable from the floor only, matching `policy.rs`).

#### Open questions
- Should a human's interactive shell blocks always default to sandboxed (yes in this spec), with a per-user config default added later?

---

### F3. CLI for scripting and agents

#### What it does
Gives humans, shell scripts, and coding agents a uniform command-line interface to `nd7d`, modelled on Rex's CLI ergonomics.

#### In scope
- **Multiplexer commands:**
  - `nd7 new [LABEL] [-- CMD]`
  - `nd7 ls`
  - `nd7 spawn [--split DIR] [--ratio N] [--label L] [--focus=false] [--wait] [-c DIR] [-s S] [-w W] [-b B] [--no-sandbox] -- CMD`
  - `nd7 split [--split DIR] [--ratio N] [--label L] [--focus=false] [--wait] [-c DIR] [-s S] [-w W] [-b B] [-- CMD]`
  - `nd7 send [--submit] [-b B] [-s S] [-w W] [TEXT]`
  - `nd7 send-key [-b B] [-s S] [-w W] KEY...`
  - `nd7 capture [--format text|vt] [--trim] [-b B] [-s S] [-w W]`
  - `nd7 wait [--for DURATION] [-s S] [-w W] TARGET`
  - `nd7 kill SESSION...`
  - `nd7 events [-s S] [--all] [--json]`
  - `nd7 block respawn [-b B]`
  - `nd7 api list|describe|call`
  - `nd7 server start|stop|status`
  - `nd7 grant add|remove|list`
- **Rex → nd7 command mapping:**

| Rex command | nd7 command | Notes |
| --- | --- | --- |
| `rex new` | `nd7 new` | Same role |
| `rex ls` | `nd7 ls` | Same role |
| `rex run -- CMD` | `nd7 spawn -- CMD` | Renamed because `nd7 run` already runs a foreground command under the Seatbelt floor |
| `rex split` | `nd7 split` | Same role |
| `rex send` / `send-key` | `nd7 send` / `send-key` | Same role, including `--submit` |
| `rex capture` | `nd7 capture` | `text` and `vt` formats first |
| `rex wait` | `nd7 wait` | Same role |
| `rex kill` | `nd7 kill` | Same role |
| `rex events` | `nd7 events` | Same role |
| `rex api list\|describe\|call` | `nd7 api list\|describe\|call` | Same role |
| `rex server start\|stop\|status` | `nd7 server start\|stop\|status` | Manages `nd7d` |
| *(none)* | `nd7 allow` / `deny` / `grant` / `block respawn` | Security and sandbox controls |

- **Target resolution:** flags `-s`, `-w`, `-b`. Resolution order: full ID → case-insensitive label → 1-based position (tab order for windows) → ID suffix (≥4 hex chars). Ambiguity changes nothing, lists candidates, and exits `3`. Multi-target commands (`kill`) resolve every target before acting. Default target is `ND7_BLOCK`; a full block ID works wherever a session is expected.
- **Output modes:** `--json` on all commands; `-q` and `--short` on listing commands; `events --json` emits NDJSON flushed after every event.
- **Exit codes:**
  - `0` — success
  - `1` — failure (including `wait --for` timeout)
  - `2` — invalid command line
  - `3` — target not found or ambiguous
  - `4` — server unreachable
  - `5` — not permitted (capability or principal denied; new vs. Rex)
  - `130` — interrupted
  - `wait` and `--wait` return the child process's exit code (mod 256).
- **Backwards compatibility:** all existing `nd7` commands (`record`, `verify`, `enroll`, `ship`, `run`, `init`, `hook-prefix`, `open`, `allow`, `deny`) remain intact.

#### Out of scope
- `nd7 do` (Lua scripting), `nd7 cp`, `nd7 forward`, `nd7 hosts`, `nd7 skill`, `nd7 terminfo`, `nd7 microphone`/`speaker`.
- `html` capture format.

#### Reuses from `nd7-core`
- `src/bin/nd7.rs` argument dispatch and `parse_duration` helper.
- `crates/nd7-proto` blocking client (proposed).

#### Acceptance criteria
- Every new command supports `--json` with stable machine-readable output.
- An ambiguous label or suffix exits `3` without mutating server state.
- `nd7 send --submit` delivers paste + Enter as a single atomic `block.input` request.
- `nd7 wait` and `nd7 spawn --wait` return the child's exit code.
- `nd7 capture` returns both visible screen and scrollback; `--trim` strips trailing blank lines/spaces.
- Integration tests invoke the real `nd7` binary against a real `nd7d` instance.

#### Open questions
- How closely `nd7 api` method names and JSON field names should mirror Rex beyond the first method set.

---

### F4. Scoped permissions per block, with audit

#### What it does
Replaces Rex's ambient full-access model with peer-verified principals, per-block scoped tokens, explicit capability grants, a strict no-widening spawn invariant, and a hash-chained server audit log.

#### In scope
- **Principals:**
  - **Owner principal:** a Unix-socket peer with the same UID (`getpeereid`) **and** not sandbox-confined (`LOCAL_PEERPID` + `sandbox_check(peer_pid) == 0`; exact mechanism verified in spike S3). Gets full access. Covers the macOS app and `nd7` invoked from a plain terminal.
  - **Block principal:** any confined peer must present a block's `ND7_TOKEN`, and `nd7d` verifies that the peer's pid is a descendant of that block's root pid. A confined peer with a missing, invalid, or mismatched token is refused completely (exit `5`).
- **Tokens:** 256-bit cryptographically random token per block, kept only in `nd7d` memory and in that block's environment. Never written to disk or returned by any API.
- **Capability classes:**
  - `read` — `block.capture`, `session.view`, `session.list`, `events`
  - `input` — `block.input` (`send`, `send-key`)
  - `lifecycle` — `session.new_split` / `new_window` (`spawn`/`split`), `block.close`, `session.destroy` (`kill`), `block.respawn`
  - `policy` — `policy.allow`, `policy.deny` (owner only)
  - `admin` — `server.stop`, `grant.add`, `grant.remove`, `grant.list` (owner only)
- **Default permissions for a block principal:**
  - `read`, `input`, and `lifecycle` on its own block and on blocks it created (tracked via a `creator` field on every block).
  - Structural `read` (`session.view`, `session.list`) on its own session, never content (`block.capture`) of sibling blocks.
  - Everything else denied unless granted.
- **Grants:** `nd7 grant add <target-block> --to <block> read|input|lifecycle`, `nd7 grant remove ...`, `nd7 grant list` — owner principal only.
- **No-widening invariant:** a block spawned by a block principal inherits the creator's `Policy` (including its `project` write root), even if `-c` requests another working directory, and can never pass `--no-sandbox`. A block can never create a child with more capabilities or a wider sandbox than it holds itself.
- **Audit log:**
  - `nd7d` appends events using `nd7_core::session_log::SessionLog`, one hash-chained log per server instance under session ID `nd7d-<uuidv7>`.
  - New event `source`: `server:nd7d`.
  - New event kinds (to be documented in [SCHEMA.md](../SCHEMA.md) as a minor schema update):
    - `api_call` — principal, method, params, result code
    - `input` — target block, verbatim text/keys (API-injected input only; never interactive human keystrokes typed in the attach client)
    - `spawn` — block ID, creator, argv, cwd, policy hash, sandboxed flag
    - `policy_change` — block ID, verb (`allow`/`deny`), path, new policy hash
    - `grant_change` — verb (`add`/`remove`), target block, grantee block, capabilities
  - `nd7 verify nd7d-<uuidv7>` and `nd7 ship` work on this log unchanged.

#### Out of scope
- Remote authentication (mTLS, SSH keys, Tailscale identity).
- Content redaction in `capture` or per-block `no-capture` flags (candidates for the next iteration).
- Interactive GUI confirmation dialogs for cross-pane grants (CLI `nd7 grant` first).

#### Reuses from `nd7-core`
- `src/session_log.rs` (`SessionLog`, BLAKE3 hash chain, `flock`, `head` sidecar, `verify`).
- `src/hook/event.rs` (`Event` envelope, `seal`).
- `src/ship.rs` and `src/vault/` (shipping the server audit chain to `nd7-vault` unchanged).

#### Acceptance criteria
- A confined process connecting to `nd7d.sock` without a token is refused (exit `5`).
- A confined process presenting another block's token (not an ancestor) is refused (exit `5`).
- A block principal can `capture` itself, receives exit `5` when attempting `capture` or `send` on a sibling block, and succeeds after the owner runs `nd7 grant add <sibling> --to <block> read` (or `input`).
- A block principal can `capture`, `send`, and `close` a child block it spawned via `nd7 spawn`.
- A child block spawned with `-c ~/other` by a block principal still cannot write under `~/other` (inherits creator's policy).
- Every `api_call`, injected `input`, `spawn`, `policy_change`, and `grant_change` is recorded in `nd7d-<uuidv7>/events.ndjson`; `nd7 verify` passes, and mutating any byte causes `nd7 verify` to exit `1` naming that frame.

#### Open questions
- Exact pid-reuse hardening mechanism on macOS (`LOCAL_PEERTOKEN` audit token vs. `LOCAL_PEERPID` + process start time; spike S3).

---

### F5. Native macOS attach client (Swift/AppKit + `nd7-render`)

#### What it does
Provides a native macOS GUI application (Swift/AppKit shell we build ourselves, hosting `nd7-render`) that attaches to the local `nd7d` server as the owner principal, displaying live terminal surfaces for sessions, windows, and splits along with each pane's sandbox status.

#### In scope
- Connects to `~/.nd7/run/nd7d.sock` as the owner principal (autostarting `nd7d` if needed).
- Session sidebar, tab bar (windows), and tiled split tree rendered directly from `session.view`.
- Create, close, and rename sessions, tabs, and splits; focus panes, toggle zoom, and drag split dividers (`session.resize_pane`).
- Subscribes to server events (`session.attach`) so layout/label/policy changes made via CLI appear live in the UI.
- Each block's data connection (`data.connect`) feeds a client-side `libnd7term` instance inside an `nd7-render` surface (Swift → C ABI): `0x04` VT snapshot on attach, `0x01` output in; keyboard/mouse/paste input and resize are encoded by `libnd7term` and sent out as `0x02`/`0x03`.
- Quitting and reopening the app reattaches to the same live sessions and screens.
- Per-pane **sandbox badge** showing sandboxed vs. unsandboxed state and active `nd7 allow` grants.
- Local copy and paste; OSC 52 clipboard reads denied by default.
- Core keyboard shortcuts:
  - `⌘T` new tab
  - `⌘D` split right, `⇧⌘D` split down
  - `⌘W` close pane (then tab)
  - `⌥⌘←/→/↑/↓` directional focus
  - `⇧⌘↩` toggle pane zoom
  - `⌘K` session switcher
- Build: `cargo` compiles `nd7-render` (with a `cbindgen`-generated C header) into a universal xcframework consumed by `apps/macos/`. A CI job for the macOS app comes later.
- Stopgap: if `nd7-render` lags behind F5, the Swift shell may draw `libnd7term` cells with CoreText first and switch the view over to `nd7-render` once ready.

#### Out of scope
- Full command palette (beyond `⌘K` session switcher), vim copy mode, Find, theme editor, floating panes, quick terminal, desktop notifications, OSC 7501 activity badges, iOS app, and remote hosts.

#### Reuses from `nd7-core`
- `libnd7term` (the external `nd7term` crate from the `libnd7term` repository, ADR-0010) and `nd7-render` (`crates/nd7-render`) via `nd7-render`'s C ABI, plus `nd7d`'s control and data protocols (F1–F4).

#### Acceptance criteria
- Rendered tab and split hierarchy matches `session.view` across creates, splits, closes, zooms, and CLI-driven mutations.
- Local keystroke echo latency p50 is under 10 ms.
- Window and divider resizes propagate `0x03` and reflow terminal output cleanly.
- Quitting and relaunching the app restores every live session's screen via the `0x04` snapshot.
- Sandbox badges accurately reflect sandboxed vs. `--no-sandbox` state and update when `nd7 allow`/`deny` runs.

#### Open questions
- ~~`wgpu` vs. `metal` crate directly; CoreText on macOS vs. a portable shaper (`swash` / `cosmic-text` / HarfBuzz) reusable on Linux (spike S2).~~ **Settled by Spike S2 & ADR-0011:** `wgpu` + `swash` + `fontdb` (lazy `mmap`) + opaque `cbindgen` C ABI.
- Code-signing / Developer ID identity for local builds and distribution.

## 5. Spikes before building

Each spike produces a short, time-boxed report under `docs/spikes/`, matching the existing spike reports:

- **S1 — `libnd7term` design spike (Done):** completed in `https://github.com/nd7-dev/libnd7term` (all milestones `C0`, `T0`–`T6` shipped at `7e4fa6b`; 100% non-kitty `libghostty-vt` 1.1.0 parity, 972/972 tests).
- **S2 — Swift ↔ Rust rendering spike (Done — [Spike S2 report](../spikes/2026-12-14-S2-rendering.md), ADR-0011):** built `crates/nd7-render` (`wgpu` on `CAMetalLayer` + `swash`/`fontdb` lazy `mmap` + `cbindgen` C ABI), `scripts/build-macos-xcframework.sh`, and `apps/macos/` Swift/AppKit local terminal MVP. Measured **0.455 ms p50** keystroke-to-present latency (target < 10 ms), 1.54 ms 80×24 SGR frame, 75.4 MB RSS, 7.0 MB Swift executable.
- **S3 — macOS peer identity (Next):** verify that `getpeereid` + `LOCAL_PEERPID` + `sandbox_check(peer_pid, NULL, 0)` reliably distinguishes unconfined owner peers from Seatbelt-confined block peers, and confirm a confined process cannot impersonate an owner. Evaluate `LOCAL_PEERTOKEN` (audit token) to eliminate PID-reuse races.

## 6. Build order

1. **Terminal core & visible local MVP (Done):** **S1** (`libnd7term` complete @ `7e4fa6b`) → **S2** (`crates/nd7-render` + `apps/macos/` local `/bin/zsh -l` terminal MVP + ADR-0011).
2. **Server vertical slice (Next):** **S3** (macOS peer identity) → **F1** (`nd7d` + `nd7-proto` on `libnd7term`) → **F2** (per-block Seatbelt sandbox) → **F3** (CLI) → **F4** (scoped principals + server audit).
3. **Attach client & permissions:** wire **F5** (`apps/macos/` + `nd7-render` onto `nd7d` control/data sockets, sidebar, tabs, splits, sandbox badges), then **F6** (interactive permission requests via `nd7 mcp` + macOS notifications).

## 7. Open questions

Not decided here; to settle during or after the spikes:

1. Should a human's own interactive shell blocks default to sandboxed (yes in this spec), with a per-user config default added later?
2. What should the default scrollback cap be (line count vs. byte cap)?
3. How far beyond the first method set should wire/API names aim for compatibility with Rex?
4. Which code-signing identity will be used for the macOS app?
