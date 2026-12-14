# Status of nd7-core

Snapshot on `main` (2026-12-14, after merging Spike S2 / ADR-0011).

`nd7-core` is a Cargo workspace (`nd7_core` + `crates/nd7-render`, edition 2024, MIT) paired with a native Swift/AppKit macOS terminal MVP (`apps/macos/`). It gives AI coding agents — Claude Code and Codex CLI — a kernel sandbox and tamper-evident audit log, and now includes the GPU terminal renderer and macOS shell on top of [`libnd7term`](https://github.com/nd7-dev/libnd7term). Recording, vault shipping, and `nd7-render` build and test on macOS and Linux; kernel sandboxing and the native GUI client are macOS-first.

## Binaries and commands

The crate builds two binaries that must live in the same directory (`nd7 run` locates `nd7-exec` beside itself and refuses to start if it is missing or writable by group or others):

- **`nd7`** (`src/bin/nd7.rs`):
  - `record` — read a hook payload from stdin and append one hash-chained frame to the session log. Always exits 0 with no stdout.
  - `verify <session-id>` — walk and verify the session's BLAKE3 chain; exit 1 at the first break.
  - `enroll <server> <token> [--rotate]` — bind this machine to a vault, verifying pinned admin keys against the enrolment token's fingerprint.
  - `ship [--every <duration>] [--prune-after <duration>]` — verify, compress, encrypt and push unshipped frames to the vault.
  - `run [--profile <file>] <program> [args...]` — run a program under nd7's Seatbelt floor profile, with agent-specific flags for `claude` and `codex`.
  - `init [claude|codex] [--global|--project] [--no-alias]` — install nd7's hooks idempotently into agent config files, record Codex's trust hash, and write shell aliases under `~/.nd7/aliases.sh`.
  - `hook-prefix` — the `PreToolUse` hook that rewrites Bash tool calls to run through `nd7-exec`.
  - `open <url>` — client for the `open` shim on a session's `PATH`; hands a URL to `nd7 run`'s broker to open outside the sandbox.
  - `allow [--session <pid>] <path>` / `deny [--session <pid>] <path>` — add or remove a writable root in a running session's policy without restarting.
- **`nd7-exec`** (`src/bin/nd7-exec.rs`) — the single executable the floor profile lets out of the sandbox via `(with no-sandbox)`. It walks its parent pid chain to find `~/.nd7/sessions/<pid>/policy.sb`, applies that profile to itself, and execs `/bin/zsh -c <command>`. It takes nothing from argv, cwd or environment, and exits 126 on any refusal.

## Subsystems

### 1. Recorder

Modules: `src/hook/` (`input.rs`, `event.rs`, `invocation.rs`, `mod.rs`), `src/session_log.rs`.

- Parses hook payloads into a typed model for the seven events the event model reads (`SessionStart`, `UserPromptSubmit`, `PreToolUse`, `PostToolUse`, `PostToolUseFailure`, `Stop`, `SessionEnd`) and keeps all other events verbatim under `kind: hook`.
- Stamps invocation facts (`ts` at nanosecond resolution, `host`, `hook_ppid`) before reading stdin.
- Appends one NDJSON line per frame under `$XDG_STATE_HOME/nd7/sessions/<session-id>/events.ndjson` (default `~/.local/state/nd7/sessions/`).
- Serializes concurrent writers via `flock` on a per-session `lock` file; verified by 16-thread unit tests and a 40-process integration test.
- Chains frames with BLAKE3 (`prev` genesis = `BLAKE3(session_id)`, `hash` over exact serialized prefix bytes) and tracks the tail in a `head` sidecar for O(1) appends.
- Repairs a missing `head` or a `head` left one frame behind by an interrupted write; refuses any other inconsistency.
- `verify` and `verify_segment` walk the chain and report the first `ChainError`.
- Plain blocking `std` I/O, no async runtime, no daemon (ADR-0003); ~5 ms wall time per `nd7 record` invocation.

### 2. Vault shipping

Modules: `src/ship.rs`, `src/vault/` (`crypto.rs`, `index.rs`, `wire.rs`, `mod.rs`). Contract: [VAULT.md](VAULT.md).

- `src/vault/` is pure (no filesystem, network or clock; OS randomness only) so the separate `nd7-vault` server repo can share the exact wire types, signing bytes, AAD and linkage rules.
- `nd7 enroll` generates an Ed25519 machine signing key, checks the vault's `SignedRecipientSet` against the enrolment token's fingerprint, and stores `machine.key`, `machine.id`, `server` and `recipients` at mode `0600` under `$XDG_STATE_HOME/nd7/vault/`.
- `nd7 ship` runs `verify_segment` over unshipped frames, compresses with zstd and encrypts in batches up to 8 MiB with ChaCha20-Poly1305 under a per-session `ChainKey` sealed to the pinned admin public keys. The server sees only ciphertext plus the clear index (`seq`, `prev`, `hash`, `ts`) for linkage checks.
- Requests are signed with Ed25519 (`X-Nd7-Machine`, `X-Nd7-Timestamp`, `X-Nd7-Body`, `X-Nd7-Signature`). Local rewrites and vault conflicts halt shipping without auto-resolving.
- Still open: the end-to-end acceptance run of [VAULT.md](VAULT.md) §10 against a real `nd7-vault` server.

### 3. macOS sandbox

Modules: `src/policy.rs`, `src/session.rs`, `src/sandbox.rs`, `src/hook_prefix.rs`, `src/agent_config.rs`, `src/ssh_proxy.rs`, `src/ssh_agent.rs`, `src/open_proxy.rs`, plus `src/bin/nd7.rs` and `src/bin/nd7-exec.rs`. Design: [DECISIONS.md](DECISIONS.md) (ADR-0007).

- **Policy rendering (`src/policy.rs`):** renders two Seatbelt (SBPL) profiles from one `Policy`:
  - `render_floor` — applied to the agent and its whole process tree. Allows writes to the project dir, temp dir, `/private/tmp/claude-*`, `~/.claude`, `~/.claude.json*` and `~/.codex`; reads everywhere except `~/.ssh`, `~/.aws` and `<state>/vault`; outbound HTTPS (`*:443`), DNS, localhost bind/inbound/outbound, and `~/.gnupg/S.gpg-agent.extra`. Allows the login keychain rewrite and `open.sock` on the floor only, plus the single exit `(allow process-exec (with no-sandbox) (literal "<nd7-exec>"))`.
  - `render_policy` — applied by `nd7-exec` to each Bash command. Same base body plus any `nd7 allow` grants, no exit, no keychain write, no `open.sock`.
  - Both end with explicit per-operation write denies (`WRITE_OPS`) on `~/.nd7`, `<state>`, `~/.codex/config.toml`, `~/.codex/hooks.json` and `~/.claude/settings.json`, placed last so no grant can override them.
- **Session and trampoline (`src/session.rs`, `src/sandbox.rs`, `src/bin/nd7-exec.rs`):** `nd7 run` creates `~/.nd7/sessions/<pid>/` (sweeping dead pids first), writes `record.json` and `policy.sb` atomically, applies the floor in `pre_exec` via `sandbox_init_with_parameters`, and removes the session directory on drop. `nd7-exec` walks `proc_pidinfo` parent pids to locate the session directory and applies `policy.sb` via `apply_to_self`.
- **Bash rewrite (`src/hook_prefix.rs`):** `nd7 hook-prefix` rewrites `PreToolUse` Bash tool calls to `<nd7-exec> -c '<command>'`, echoes the full `tool_input` object, sets `permissionDecision: "allow"`, and stays idempotent. Silent outside an `ND7_SESSION`.
- **Agent setup (`src/agent_config.rs`):** `nd7 init` writes `record` and `hook-prefix` hooks idempotently into `~/.claude/settings.json` (exec form) and `~/.codex/config.toml` (including Codex's approval hash so Codex does not prompt), and writes `claude`/`codex` aliases into `~/.nd7/aliases.sh` sourced from `~/.zshrc` (and `~/.bashrc` if present).
- **Brokers running inside `nd7 run`:**
  - **SSH agent proxy (`src/ssh_proxy.rs`, `src/ssh_agent.rs`):** serves `<session>/ssh.sock` as `SSH_AUTH_SOCK` when an upstream agent is present, allows reading `~/.ssh/known_hosts`, logs a one-line description of every ssh-agent frame to `<state>/ssh-agent.log`, and forwards everything. No filtering yet.
  - **Open broker (`src/open_proxy.rs`):** puts an `open` shim first on `PATH` that calls `nd7 open`, talking to `<session>/open.sock` (reachable from the floor only). Opens a single `https://` URL anywhere or `http://` to `localhost`/`127.0.0.1` via `/usr/bin/open` outside the sandbox; refuses everything else; logs verdicts to `<state>/open.log`.
  - **GPG stand-in (`src/bin/nd7.rs`, [Spike F](spikes/2026-09-23-F-gpg-agent.md)):** launches `gpg-agent`, creates a temporary `GNUPGHOME` symlinking `pubring.kbx`, `gpg.conf` and `S.gpg-agent -> ~/.gnupg/S.gpg-agent.extra` (the restricted socket, blocking key export, loopback pinentry and agent control), and copies `trustdb.gpg` so gpg does not die on Seatbelt's `EPERM`.

### 4. Terminal renderer & native macOS MVP (`crates/nd7-render`, `apps/macos/`)

Modules: `crates/nd7-render/src/` (`atlas.rs`, `font.rs`, `scene.rs`, `shader.wgsl`, `gpu.rs`, `surface.rs`, `ffi.rs`), `scripts/build-macos-xcframework.sh`, `apps/macos/Sources/Nd7Terminal/` (`main.swift`, `AppDelegate.swift`, `TerminalView.swift`, `PtyProcess.swift`, `KeyMapping.swift`). Design: [DECISIONS.md](DECISIONS.md) (ADR-0009..0011), [docs/rex/libnd7term.md](rex/libnd7term.md), [Spike S2](spikes/2026-12-14-S2-rendering.md).

- Consumes `nd7term` pinned to `https://github.com/nd7-dev/libnd7term` (`7e4fa6b`, 100% non-kitty `libghostty-vt` 1.1.0 parity, 972/972 tests).
- `wgpu` GPU renderer (`metal` + `wgsl` on macOS attaching directly to `CAMetalLayer`; Vulkan on Linux; offscreen target for tests/benchmarks) drawing 2 instanced calls/frame (`RectInstance` + `GlyphInstance`).
- Portable `swash` + `fontdb` + `memmap2` font stack with O(1) ASCII cache and lazy `mmap` fallback loading for Apple/Noto Color Emoji, symbols, and CJK into dual dynamic shelf-packed atlases (`R8Unorm` + `Rgba8UnormSrgb`).
- Minimal opaque C ABI (`Nd7Surface*`, `cbindgen` header + `module.modulemap`) packaged into `build/Nd7Render.xcframework`; OSC 52 clipboard reads denied by default.
- Native Swift/AppKit local terminal MVP (`apps/macos/`) spawning `/bin/zsh -l` via `openpty` + `posix_spawn` (`POSIX_SPAWN_SETSID`). Measured **0.455 ms p50** keystroke-to-present latency (target < 10 ms), 1.54 ms 80×24 SGR frame, 75.4 MB RSS, 7.0 MB executable.

## Milestones ([PHASE-1.md](PHASE-1.md))

- **Done:** M0 (schema & frame format), M1 (one event in/out), M3 (Phase 1 event kinds), M4 (BLAKE3 hash chain, flock, head repair, verify), M6 (latency benchmarks & error exit codes), M7 (size check & verbatim content policy, ADR-0006).
- **Partly done:**
  - M2 (real Claude Code session): installed globally and `Bash` response/`hook_ppid` verified; `Write`/`Edit`/`Read` payload fixtures still to capture.
  - M8 (release hygiene): CI and MIT `LICENSE` done; clean-checkout `cargo install` and README install verification still to confirm.
  - M9 (ship to a vault): `enroll`/`ship` and `vault` module implemented; end-to-end acceptance run of [VAULT.md](VAULT.md) §10 against a real `nd7-vault` still open.
- **Dropped:** M5 (terminal reader — `nd7 sessions` / `nd7 show`), dropped 2026-09-19 in favour of programmatic consumers and the vault viewer.

## Work in flight

One unmerged remote branch exists: `origin/control-ssh-connections-with-an-allow-list` (3 commits ahead of its base, 27 behind `main`).

- Adds `toml` to `Cargo.toml` and introduces `src/config.rs`, a strict TOML parser (`#[serde(deny_unknown_fields)]`) for `~/.nd7/config.toml` and `~/.nd7/sessions/<pid>/config.toml`.
- Currently defines `[ssh] hosts = [...]` as the start of host-allowlist filtering for the ssh-agent proxy. Not yet wired into `ssh_proxy.rs`.
- `libnd7term` (`https://github.com/nd7-dev/libnd7term`, pinned at `7e4fa6b`): complete non-kitty `libghostty-vt` 1.1.0 parity (972/972 tests, pure safe Rust API).
- Spike S2 (`crates/nd7-render` + `apps/macos/` local Swift/AppKit terminal MVP): merged to `main`; measured 0.455 ms p50 keystroke-to-present latency on `CAMetalLayer` ([Spike S2 report](spikes/2026-12-14-S2-rendering.md), [ADR-0011](DECISIONS.md)).
- Next up: `nd7d` + `nd7-proto` on both sockets (F1), blocks under the allow-all profile (F2), the CLI (F3), the S3 enforcement checks, then scoped principals (F4) — see [ADR-0012](DECISIONS.md) and [ADR-0013](DECISIONS.md). After that, wiring `apps/macos/` into `nd7d` (F5); the sandbox tightens before interactive permission requests via `nd7 mcp` (F6).

## Known limits

- Network egress is filtered by port (`*:443` plus localhost), not by hostname.
- Port 22 is not open, so `git` over SSH does not connect (even though the ssh-agent proxy is wired up).
- `Write`, `Edit` (Claude Code) and `apply_patch` (Codex) execute inside the agent process and see only the floor profile; `nd7 allow` widens Bash commands only.
- `ps` and `pgrep` are denied under the Seatbelt floor.
- Linux sandboxing (Tier 2) is not yet built (`nd7 run` and `nd7-exec` exit 2 on non-macOS).
- Tests cannot run inside an active `nd7 run` session (`ND7_SESSION` set), because Seatbelt refuses nested profiles and `nd7-exec` treats an already-confined process as a pass-through.

## Doc drift to fix later

- `src/bin/nd7.rs` module doc comment still says `` `sessions` and `show` arrive with milestone M5 ``.

## How to build and test

Use the `Makefile` targets (run from a plain terminal, outside `nd7 run`):

- `make check` — runs `fmt`, `clippy` and `test` in CI's order.
- `make unit` — library and binary unit tests (`--features test-seams`).
- `make integration` — tests under `tests/`.
- `make e2e` — `nd7_exec` and `nd7_exec_e2e` against a scratch `~/.nd7`.
- `make install` — `cargo install --locked --path .`.

CI (`.github/workflows/ci.yml`) runs `cargo fmt --check`, `cargo clippy --all-targets --features test-seams -- -D warnings`, `cargo clippy -p nd7-render --all-targets -- -D warnings`, `cargo test --features test-seams`, and `cargo test -p nd7-render` on `ubuntu-latest` and `macos-latest`.

## New direction

Work is shifting toward building `nd7` in Rust as a replica of Superlogical's Rex terminal and multiplexer with stronger security, capability scoping, kernel sandboxing per pane, and tamper-evident auditing. See [docs/rex/](rex/README.md) for the research on Rex and [docs/rex/nd7-direction.md](rex/nd7-direction.md) for the draft direction and open design questions. The first five features are specified in [docs/rex/first-five.md](rex/first-five.md) and accepted in [ADR-0008](DECISIONS.md). We will build our own terminal core (`libnd7term`) and renderer (`nd7-render`) in Rust, with a Swift shell on macOS ([ADR-0009](DECISIONS.md), [libnd7term.md](rex/libnd7term.md)).
