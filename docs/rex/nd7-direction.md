# Direction: nd7 as a Security-Hardened Rust Replica of Rex

Status: **active roadmap** — the first five features are defined in [first-five.md](first-five.md) (ADR-0008), our Rust terminal core/renderer in [libnd7term.md](libnd7term.md) (ADR-0009, ADR-0010, ADR-0011), and Spike S1 (`libnd7term` @ `7e4fa6b`) + Spike S2 (`nd7-render` + `apps/macos/` local MVP) are complete; everything beyond F1–F5 remains proposed. This document records the overall goal, how existing `nd7-core` pieces map onto Rex, the security differentiators we want to design for, open decisions, and a draft milestone ladder.

## Goal

Build `nd7` in Rust into a replica of Superlogical's Rex terminal and multiplexer — preserving Rex's core developer and AI-agent workflow features — with stronger authentication, capability scoping, per-pane kernel sandboxing, and tamper-evident auditing built in from the start.

## What `nd7-core` already has that maps onto Rex

| nd7 today ([STATUS.md](../STATUS.md)) | Rex counterpart | What changes |
| --- | --- | --- |
| `nd7 run` floor + `nd7-exec` trampoline (`policy.rs`, `sandbox.rs`) | None — Rex explicitly refuses to sandbox panes | Every block spawns under a per-block kernel policy; policy can be expressed in block `options_schema` |
| `session_log` BLAKE3 hash chain + `vault` shipping (`session_log.rs`, `ship.rs`, `vault/`) | None — operational journal logs only | Audit log records API calls, input injection, block captures, spawns, resume decisions, and policy changes, shippable to `nd7-vault` |
| `ssh_proxy.rs` + `ssh_agent.rs` (plus the `[ssh] hosts` allowlist branch) | Per-terminal `SSH_AUTH_SOCK`, `rex forward ssh-agent` | Filtered and logged SSH agent forwarding per session/block |
| `open_proxy.rs` + `open` shim | `rex open` / `BROWSER=rex-open` | Client/host URL opening gated by explicit scheme/host policy |
| `agent_config.rs` (`nd7 init`) | `rex skill setup` | Unified idempotent installer for agent skills, hooks, and shell setup |
| `hook_prefix.rs` (Bash `PreToolUse` routing) | Agent `SessionStart` hooks | Continues routing agent commands under per-call policies alongside native terminal hooks |
| `nd7 allow` / `nd7 deny` | None | Live per-block policy widening and revocation without restarting the pane |
| `libnd7term` + `crates/nd7-render` + `apps/macos/` (ADR-0009..0011) | `libghostty` + Rex Mac app | Pure-Rust VT core, portable `wgpu` + `swash`/`fontdb` renderer, and native Swift/AppKit `CAMetalLayer` terminal MVP (0.455 ms p50 keystroke latency) |

## Security differentiators to design for

Drawn from the gaps documented in [server-api.md](server-api.md), [cli-and-agents.md](cli-and-agents.md), [lua-and-config.md](lua-and-config.md), [protocols.md](protocols.md), [clients.md](clients.md), and [server-and-security.md](server-and-security.md):

1. **Real authentication:** replace transport-only ambient trust with explicit client authentication (mTLS / Noise with device keys, SSH keys, or short-lived tokens) and drop or heavily gate anonymous TCP listeners.
2. **Capability-scoped per-block tokens:** inject a scoped token into each pane rather than granting ambient full server access. Separate capabilities (`capture`/read, `send`/input, `spawn`/lifecycle, `admin`, `fs`/`cp`, `remote_exec`). Enforce block ownership and "close only what you created" on the server, and support per-block flags such as `no-capture` / `no-input` for secret-bearing panes.
3. **Sandboxed Lua (`mlua`):** curated standard library (no raw `io`, `os`, `package.loadlib`, or `debug`), memory and instruction limits, capability manifests per script/action pinned by content hash, and `exec` routed through OS sandboxing. Use Lua 5.4 / Luau coroutines or async so prompts can yield cleanly inside `pcall`.
4. **Sandbox-aware program resume:** instead of refusing every `wrapped` program (which disables resume for `nd7 run claude` under Rex), record the sandbox policy hash alongside the inner argv and relaunch under the matching nd7 sandbox profile (refusing or prompting if the policy changed).
5. **Token & control-env scrubbing:** hard-strip `OSC7577_TOKEN` and control-socket environment variables from sandboxed children so a confined process cannot forge resume commands or reach unscoped control sockets.
6. **Authenticated program status:** keep OSC 7501 for compatibility, and add an authenticated side channel (Unix socket + per-pane token, or signed key) so `nd7` itself — which observes real tool approvals and hooks — can emit verified status rendered distinctly from untrusted PTY output.
7. **Encrypted snapshots at rest:** encrypt persisted session state and saved resume commands using OS key storage (e.g. macOS Keychain), rather than storing plaintext at mode `0600`.
8. **Safer resume defaults:** default `--dangerously-skip-permissions` and `--yolo` to `"drop"` (or require explicit opt-in) instead of silently keeping them across restarts; optionally confirm exact escaped argv on first resume.
9. **Terminal permission policies:** first-class policies for OSC 52 clipboard read/write, OSC 8 / custom-scheme links, and Remote Control GUI actions, plus event-stream filtering so clipboard/selection text is never broadcast to unprivileged listeners.
10. **Zero-downtime upgrades:** hold PTY masters in a minimal holder process or pass file descriptors over `SCM_RIGHTS` so server upgrades do not kill running sessions.
11. **Minimal-attack-surface builds:** Cargo feature flags to omit remote transports, file transfer, audio blocks, or scripting where not needed.

## Compatibility stance (proposed)

- **Protocols verbatim:** implement OSC 7501 (Program Status) and OSC 7577 (Program Resume) verbatim, validated against the published spec test vectors in [protocols.md](protocols.md), so existing agents and editors work out of the box.
- **Proven API shapes to adopt:** typed immutable UUIDv7 IDs (`kind:<uuid>`), deterministic target resolution (ID → label → position → ≥4-char suffix, exit `3` on ambiguity), self-describing JSON-Schema API (`help.all`, `api list`/`describe`), gapless `seq` + snapshot + 8 MiB backpressure disconnect, separate ticket-gated data plane, `idempotency_key`, atomic layout creation, and atomic `input` parts (`paste` + `key`).

## Open decisions for the next planning session

Listed as questions only; none of these are decided yet:

1. **Terminal emulation core:** link `libghostty` via its C ABI, or use a pure-Rust VT core (`alacritty_terminal`, `wezterm-term`, or `vt100`)? — **decided 2026-12-12: our own libnd7term, Rust-native, modelled on Ghostty (ADR-0009).**
2. **Client UI:** native macOS app (Swift + `libghostty`), cross-platform Rust GPU GUI (`wgpu`/`winit` or `gpui`), or a TUI attach client first? — **decided 2026-12-12: Swift/AppKit shell we build, hosting our nd7-render; no libghostty (ADR-0009, superseding ADR-0008's client clause).**
3. **Wire protocol & compatibility:** JSON over HTTP/WebSocket on Unix sockets (Rex-like) or another framing; how closely should CLI commands and API method names mirror Rex?
4. **Async runtime for the server:** introduce `tokio` for the long-running server (amending ADR-0003 for the server only while keeping `nd7 record` synchronous blocking `std` I/O)?
5. **Cargo workspace layout:** split into crates (`nd7-core`, `nd7-proto`, `nd7-server`, `nd7-cli`, `nd7-client`) or keep a single crate during early milestones? — **settled incrementally (ADR-0010, ADR-0011): `libnd7term` lives in its own repo; `nd7-core` is now a Cargo workspace with root `nd7-core` + `crates/nd7-render` (and `crates/nd7-proto` + `crates/nd7d` next).**
6. **Scripting engine:** `mlua` with Lua 5.4 vs. Luau; how closely should the config API match Rex's `init.lua` (`rex.*` vs. `nd7.*`)?
7. **Platform order:** macOS first (Seatbelt already exists in `nd7-core`), then Linux server (Landlock + seccomp-bpf + namespaces + cgroups v2); where do Windows and FreeBSD fit? — **decided for the first five: macOS only (ADR-0008).**
8. **Remote transport order:** `ssh://` bootstrap first; since Tailscale `tsnet` is Go-only, should Tailscale use `tailscaled`'s LocalAPI, be deferred, or be replaced by direct WireGuard/Noise? Where do pairing relays fit?
9. **Roadmap integration:** how does the existing Phase 1–4 roadmap in [VISION.md](../VISION.md) (kernel effects via Endpoint Security/fanotify, policy derivation, undo, `nd7-vault`) fold into the multiplexer architecture?

## Draft milestone ladder (for discussion)

Superseded for the first five features by [first-five.md](first-five.md).

- **R0 — Workspace & protocol crate:** settle Cargo workspace layout, typed IDs, JSON-Schema self-describing API definitions, auth/capability token types, and wire framing.
- **R1 — Headless server + core CLI:** persistent server owning PTYs (`sessions` → `windows` → `blocks`), `new`, `ls`, `run`, `split`, `send`, `capture`, `wait`, `events`, `kill`. Every block spawns under an `nd7` sandbox policy with a scoped capability token, and every API call / input injection / lifecycle event lands in the hash-chained audit log.
- **R2 — Attachable client:** streaming data plane (`data.connect` + `/api/data`), terminal rendering, tabs/splits/zoom/focus, copy mode, Find, and command palette.
- **R3 — Session restore & resume protocols:** OSC 7577 verbatim + sandbox-aware resume (policy hash binding), encrypted snapshots at rest, resume trust rules with safe defaults.
- **R4 — Sandboxed Lua config & scripting:** `mlua` runtime with capability manifests, `init.lua`, keymaps/sequences/modes, typed custom actions, `nd7 do`, and `ui.input`/`ui.pick`.
- **R5 — Remote hosts & brokers:** `ssh://` bootstrap, filtered `ssh-agent` forwarding, `open` broker with URL policy, `cp` and port forwarding under explicit capabilities.
- **R6 — Program status, activity UI & notifications:** OSC 7501 + authenticated side channel driven by `nd7`, tab indicators, activity view, and rate-limited notifications.
