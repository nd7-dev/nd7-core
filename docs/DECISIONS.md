# Decisions

One entry per settled decision, newest last. Never edit an accepted entry;
supersede it with a new one and link both ways.

## Template

```
## ADR-NNNN: <short title>

- Date: YYYY-MM-DD
- Status: proposed | accepted | superseded by ADR-MMMM

### Context
What forced the decision. Facts, constraints, links.

### Decision
What we chose, in one or two sentences.

### Alternatives considered
Each with the reason it lost.

### Consequences
What becomes easier, what becomes harder, what we must revisit and when.
```

---

## ADR-0001: Start with hooks-captured intent, kernel effects later

- Date: 2026-09-17
- Status: accepted

### Context

The goal is an independent record of what an AI coding agent did. The
strongest evidence is kernel-observed effects (Endpoint Security on macOS,
fanotify/seccomp-notify on Linux) attributed to the agent's process tree. The
weakest is the agent runtime's own account of its intent, exposed by Claude
Code through hooks that deliver a JSON payload per event.

Kernel collection needs entitlements or root, a long-running daemon, per-OS
code, and a process-attribution model. Hook collection needs a settings.json
entry and a binary that reads stdin.

The competitor we compare against, nono, went the other way: confine first,
and log policy decisions and session boundaries rather than operations
(see COMPETITIVE-NOTES.md).

### Decision

Phase 1 records intent only, from Claude Code hooks, into the final log
format. Every event carries a `source` that names its evidence class
(`intent:*` vs `effect:*`), and the schema stores the join keys (`ts`, `cwd`,
`argv`, `paths`, `hook_ppid`, `tool_use_id`, `host`) that kernel attribution
will need, so effect events can be added to the same log without a format
change.

### Alternatives considered

- **Kernel effects first.** Stronger evidence, but weeks before a first
  readable session, platform-specific from day one, and the schema would be
  designed without seeing what agents actually do. Lost on time to feedback.
- **Both at once.** Doubles the surface while the schema is still moving.
- **Intent only, forever (a transcript exporter).** Cheap, but it is just a
  restatement of the agent's own transcript and cannot support enforcement or
  undo. Lost on vision.

### Consequences

- Easier: ships in days, runs anywhere Claude Code runs, forces the schema and
  storage decisions early and against real data.
- Harder: every Phase 1 claim must be qualified. The log and the reader must
  say "intent, not effect" explicitly, or users will over-trust it.
- Must revisit: when the first effect source lands, check that the join keys
  chosen here are sufficient. If a key is missing (likely candidates: the
  agent's own pid rather than the hook's ppid, or a per-tool-call nonce in
  the environment), add it in a minor schema version.

## ADR-0002: Phase 1 hook set, frame writer and registration form

- Date: 2026-09-18
- Status: accepted

### Context
SCHEMA.md §6 left four questions open that blocked writing the first frames:
whether to subscribe to `PostToolUseFailure`, whether `Stop` is default,
which frame format the writer emits, and (found while installing) how the
hook must be registered for `hook_ppid` to be useful.

### Decision
Subscribe to `PostToolUseFailure` and record it as `tool_result` with
`ok: false` and the `error` string as `tool_response`. Record `Stop` as
`turn_end` by default. Write NDJSON frames now (SCHEMA.md §5 option A), with
option C, a packed container produced from the same bytes, as the stated
plan. Register the hook in exec form (`"command": "nd7", "args": ["hook"]`).

### Alternatives considered
- Ignore `PostToolUseFailure`: silent gaps where a command failed; the success
  response carries no exit code (verified), so failures would be invisible.
- `Stop` opt-in: loses the turn boundary that groups tool calls for readers.
- Binary frames from day one: nothing standard reads them while the schema is
  still moving.
- Shell-form registration: measured ~6 ms extra per hook for `sh -c`, and
  `hook_ppid` becomes the shell's pid instead of the agent's.

### Consequences
- Easier: every failed command is in the log with its exit code; readers can
  pair call/result by `tool_use_id` and show status.
- Harder: `last_assistant_message` and `bashEditDiff` make frames large;
  the content policy (SCHEMA.md §6.1) must be decided before M7.
- Must revisit: when the packed container lands, hashes must be computed over
  the NDJSON bytes so packing does not change them.

## ADR-0003: Library plus thin binaries, no async runtime, no daemon

- Date: 2026-09-18
- Status: accepted

### Context
The first binary used a tokio runtime and a spawned thread for a blocking
stdin read and one file append. While installing the hook we asked whether a
long-running daemon holding the log's file descriptor would cut latency, and
measured where a hook invocation actually spends its time on this laptop
(debug build, 200 iterations, ~0.4 ms loop overhead included):

| step | cost |
|---|---|
| spawn any process | ~3.6 to 3.9 ms |
| `sh -c` wrapper (shell-form registration) | ~6 ms on top |
| nd7 startup, stdin, parse, runtime init | ~3 ms on top |
| open, append, close the log | ~1 ms |
| counting lines for `seq` on a 5k-line log | ~8 ms on top |

A `nc` client that only spawns and connects to a socket cost ~8 ms, the same
as the whole nd7 binary. A release build was not measurably faster.

### Decision
Structure the crate as a library, `nd7_core`, with thin binary targets
(`nd7audit` first). Use plain blocking std I/O in the hook path; no tokio.
Do not build a daemon for latency. Register hooks in exec form. Remove the
seq scan with the `head` sidecar (M4) rather than with a resident process.

### Alternatives considered
- **Daemon with a thin client.** Saves at most the ~1 ms append; the client
  still pays spawn and connect. Adds lifecycle, crash durability (buffered
  events lost, or an ack round trip), and version skew: the daemon keeps old
  code in memory, which breaks the rebuild-and-go workflow.
- **Keep tokio.** Nothing in the hook is concurrent; the runtime is startup
  cost and binary size for no work.
- **`async: true` hooks.** Removes the wait from the agent entirely but `-p`
  sessions kill async hooks at teardown and completion order is not
  guaranteed. Kept as an option for noisy, low-value events only.

### Consequences
- Easier: the binary is ten lines; every `cargo build` is live on the next
  hook; the writer is reusable by any producer.
- Harder: nothing. The seam for a future single-writer daemon is the
  `SessionLog` type: a socket-backed implementation with a build-id handshake
  and direct-write fallback fits behind it when the Phase 2 collector arrives.
- Must revisit: after `head` lands, remeasure against the 5 ms p99 target.

## ADR-0004: One binary, `nd7`, with `record` as the hook command

- Date: 2026-09-19
- Status: accepted; refines the naming in ADR-0002 and ADR-0003

### Context
ADR-0003 introduced a library plus thin binaries and named the first binary
`nd7audit`, installed on `PATH` as `nd7` through a symlink, with `hook` as
its only subcommand. Once `verify`, `sessions` and `show` were in sight it
was clear there is one user-facing tool, not several, and that `hook`
described how Claude Code calls us rather than what we do.

### Decision
The binary is `nd7`. Its subcommands are verbs: `record` (what hooks call),
`verify`, `sessions`, `show`. `hook` remains an accepted alias of `record`
until M8. Other kinds of program that arrive later, such as the Phase 2
collector daemon, get their own names (`nd7d` or `nd7-collector`) rather
than becoming faces of the CLI.

### Alternatives considered
- Keep `nd7audit` and the symlink: one more install step and a name that
  does not match what users type.
- Keep `hook` as the command: accurate for Claude Code, wrong for the Codex
  and collector producers that will feed the same writer.

### Consequences
- `cargo install --path .` yields `nd7` directly; the README loses the
  symlink step.
- `nd7 record` always exits 0, reporting failures on stderr, as the
  architecture requires; unknown commands exit 2 with usage.
- ADR-0002 and ADR-0003 keep their original wording per this log's rule.


---

## ADR-0005: Ship logs to a vault the machine encrypts for, not the vault

- Date: 2026-09-19
- Status: proposed

### Context
The hash chain proves a log is unchanged only if the verifier trusts the
head; whoever can write the file can rewrite the chain. A prompt copy on a
server the agent cannot reach turns the chain into evidence. The frames hold
everything the agent saw, including secrets, so a stolen server or a
compromised operator must yield nothing readable, and a single leaked key
must not expose more than one organisation.

### Decision
`nd7 ship` batches unshipped frames per session, verifies them locally,
compresses, and encrypts each batch with a per-chain key wrapped to the
public keys of the organisation's admins. The server, `nd7-vault`
(separate repo), stores ciphertext plus a clear index of `seq`, `prev`,
`hash`, `ts`, verifies chain linkage only, and never holds a decryption key.
Machines authenticate with a per-machine Ed25519 key that signs every
request over HTTPS. Admins log in through pluggable providers (OIDC first);
no passwords are stored. The full contract is [VAULT.md](VAULT.md).

### Alternatives considered
- Server-side encryption under a vault master key: one key opens
  everything; a dumped database plus that key is total loss.
- Per-organisation key held by the server: still readable by the operator
  and by anyone with the database and the key file.
- One request per frame: hundreds of round trips per session for no gain;
  frames stay the addressable unit, batches the transfer unit.
- Shipping from inside the hook: network in a path budgeted in milliseconds.
- Password login with Argon2id: another secret to protect and the wrong
  shape for organisations that already have an identity provider.

### Consequences
- The vault cannot check that a frame's bytes hash to its `hash`; only the
  machine (before shipping) and the admin (after decrypting) can. Linkage
  checks on the index still catch every local rewrite on the next push.
- This repo grows a `vault` module with the batch format, crypto and
  request signing, so the machine and the server share one definition.
- Admin keys open a whole organisation; the mitigations are hardware-backed
  keys, few admins, and rekeying on suspicion.
- `ts` is readable on the vault; revisit if working-hours metadata is
  itself sensitive for a deployment.

## ADR-0006: Store frame content verbatim, and leave two events unregistered

- Date: 2026-09-19
- Status: accepted

### Context
SCHEMA.md §6.1 left the content policy open: `Write` and `Edit` inputs carry
whole files, `Read` responses carry file contents, and `Bash` responses carry
`bashEditDiff`, a full diff of every file the command touched. The options
were verbatim, verbatim up to N KiB then hash and truncate, or hash-only for
known content fields. M7 supplied the numbers. A 116-event session of about
1.5 hours came to 365 KB, median frame 1.5 KB, largest 49.7 KB; the largest
session recorded since is 1487 frames over about ten hours and 4.8 MB
uncompressed, of which 702 frames were `MessageDisplay` or `PostToolBatch`.

### Decision
Store content verbatim. Drop `MessageDisplay` and `PostToolBatch` from the
default registration set in the README; both remain recordable by anyone who
adds them, and both still land as `kind: hook` if they do.

### Alternatives considered
- **Truncate above a threshold and store a hash.** The data says there is
  nothing to buy: megabytes per working day is not a problem worth a lossy
  log. It would also throw away `bashEditDiff`, which is the closest thing
  Phase 1 has to effect evidence and is already computed for us.
- **Hash-only for known content fields.** Same loss, and it makes every
  reader ask the filesystem for bytes that may already have changed, which
  is exactly the question the log exists to answer.
- **Keep all 33 events registered.** `MessageDisplay` is streamed assistant
  text and `PostToolBatch` repeats every tool response of a batch that
  `PostToolUse` already recorded. Neither carries anything a sandbox or an
  undo needs, and together they were 702 of 1487 frames.

### Consequences
- Frames hold secrets the agent read, in the clear, on disk. That is the
  premise the vault is designed around (ADR-0005, VAULT.md §2) and it is why
  frames are encrypted on the machine before they ship.
- Sessions are roughly halved by the registration change, which moves the
  ship and prune costs of VAULT.md §7 in the same direction.
- SCHEMA.md §6 questions 1 and 3 are closed; §6.2 was already decided.
- Must revisit if a single session's log grows past what a machine should
  hold, or if a producer other than Claude Code emits content of a different
  order of magnitude.

## ADR-0007: Sandbox Claude Code with one Seatbelt floor and a trampoline, and refuse every other profile

- Date: 2026-09-21
- Status: accepted

### Context
Seatbelt applies one profile to a process tree and refuses any attempt by a
confined process to apply a different one: looser, tighter, a superset, a
subset, or the same rules with other parameters all fail with EPERM; only a
semantically identical profile is accepted, as a no-op. Two consequences
were measured (docs/spikes/2026-09-20-C-trampoline.md): a session's boundary
cannot change while it runs, and Claude Code's own per-command sandbox, which
wraps each Bash call in `sandbox-exec`, cannot start under an outer profile.
Depending on the outer rules it either exits every Bash call with code 71 or
fails to initialise and disables itself for the session, silently.

Three facts made a design possible. The SBPL exec modifier `(with no-sandbox)`
lets exec of one literal path leave the sandbox; the child is unconfined and
may apply any fresh profile. A `PreToolUse` hook can rewrite a Bash command
and force-allow it. And a process can read its parent-pid chain from inside
the floor, so a helper can find its session by ancestry, which a caller
cannot forge.

### Decision
- `nd7 run` applies one profile, the floor, to `claude` and its whole tree.
  The floor allows the project, the temp dir, `~/.claude`, Claude Code's
  scratch, HTTPS and DNS, and denies everything else, including writes under
  `~/.nd7` and the state root `~/.local/state/nd7` by a per-operation rule
  placed last.
- The floor has exactly one exit: `nd7-exec`, found next to the `nd7` binary.
  A `PreToolUse` hook installed by `nd7 run` via `--settings` rewrites every
  Bash command to `nd7-exec -c '<command>'`. `nd7-exec` finds its session by
  walking parent pids to `~/.nd7/sessions/<pid>`, reads that session's policy,
  applies it to itself and execs the shell. It takes nothing from argv, cwd or
  environment, and it refuses, exit 126, without a session or a policy.
- Every other profile is refused by the kernel. Claude Code's sandbox is
  turned off for the session by the same `--settings` flag so the refusal does
  not cost a broken tool call; the floor would refuse it regardless.
- `nd7 allow` and `nd7 deny` edit the session's grants; the next command runs
  under the new policy. There is no daemon and no socket.

### Alternatives considered
- **Let `/usr/bin/sandbox-exec` out through a second exit**, so Claude Code's
  sandbox works under ours. Measured to work, and rejected: a Bash command
  then ran under Claude Code's profile alone, with nd7 no longer on top of it.
- **Intercept Claude Code's `env … sandbox-exec -p <profile>` invocation**
  with an nd7 binary named `env` on PATH, and apply the intersection of its
  profile and the floor. Measured to work end to end, including Claude Code's
  domain-filtering proxy (docs/spikes/2026-09-21-D-interposer.md). Shelved:
  it stands on how Claude Code spawns processes, which is not API. It is the
  fallback if hostname filtering is wanted before nd7 has its own proxy.
- **A broker daemon** the sandboxed side asks to run commands, over a unix
  socket with descriptor passing (docs/spikes/2026-09-20-A-broker.md). Works;
  the trampoline gives the same per-call policy with no daemon, no protocol
  and no 104-byte socket path limit.
- **Floor only, restart to widen.** The fallback that remains if the hook
  ever stops applying: `--resume` under a wider floor costs about 3 seconds.
- **A Linux microVM.** More control and no nesting problem, at the cost of the
  developer's environment. It is Tier 2, not a replacement.

### Consequences
- Nothing inside the sandbox can loosen it, and nothing depends on how Claude
  Code spawns processes. If the hook stops applying, commands run unprefixed
  under the floor, which is never wider: the failure is closed.
- Claude Code's `/sandbox` settings have no effect under nd7, and hostname
  filtering is lost until nd7 has a proxy. Both are stated in the README.
- Write and Edit run inside the `claude` process and see only the floor;
  `nd7 allow` reaches Bash. Widening them means a restart.
- Three Seatbelt behaviours are now load-bearing and documented in
  `policy.rs`: per-operation rules beat class rules regardless of order;
  inside `require-not` a wildcard port never matches; `(trace)` is dead on
  current macOS. The exit binary must never take a policy path from anything
  the caller controls; two escapes of a naive version are recorded in the
  spike and in `tests/nd7_exec.rs`.
- Must revisit if Apple removes `no-sandbox`, if Claude Code stops honouring
  `PreToolUse` `updatedInput`, or when recorded sessions give an exec
  allowlist for the floor.

#### Addendum 2026-09-22: Codex
Codex CLI 0.155.1 needed no second mechanism: its hook payload and reply are
Claude Code's, and its shell tool is `Bash`, so `nd7 hook-prefix` and the
trampoline serve it unchanged. Four things were added: `~/.codex` as a write
root (without it Codex cannot start), `-s danger-full-access` so it does not
apply its own Seatbelt profile, `--dangerously-bypass-hook-trust` because a
hook given with `-c` carries no trust hash, and `developer_instructions` as
the `--append-system-prompt` analogue. A second trailing deny now keeps both
agents' configuration files unwritable, so a session cannot change what the
next one starts with. Measurements: `docs/spikes/2026-09-22-E-codex.md`.

## ADR-0008: First five multiplexer features, macOS only, native macOS client

- Date: 2026-12-12
- Status: accepted; client clause (Swift + libghostty) superseded by ADR-0009

### Context
The project direction is expanding from a standalone hook recorder and sandbox
wrapper into a security-hardened Rust replica of Superlogical's Rex terminal
and multiplexer (see [rex/nd7-direction.md](rex/nd7-direction.md)). We needed
to choose the initial vertical slice, target platforms, and attach-client form
so engineering can begin with clear boundaries.

### Decision
Build the first five features defined in [rex/first-five.md](rex/first-five.md)
for **macOS only**:
1. F1: Persistent server with sessions, windows, and blocks.
2. F2: Every block runs in a Seatbelt sandbox (reusing the floor + `nd7-exec`
   trampoline).
3. F3: CLI for scripting and agents.
4. F4: Scoped permissions per block, with hash-chained audit logging.
5. F5: Attach client built as a **native macOS app in Swift + `libghostty`**.

The server, CLI, sandbox, and audit subsystems remain in Rust; only the macOS
attach client is Swift.

### Alternatives considered
- **TUI attach client first (like `tmux attach`).** Faster to ship and pure
  Rust, but rejected by the owner in favour of starting directly with the
  native macOS app.
- **Rust GPU GUI (`wgpu`/`winit` or `gpui`).** Single-language stack, but
  rejected for the same reason in favour of native macOS + `libghostty`.
- **Program status (OSC 7501) or session restore/resume (OSC 7577) in place of
  F4 or F5.** Deferred to the next five so the first slice delivers scoped
  security, auditing, and human attachment end to end.
- **macOS and Linux server together from day one.** Deferred; macOS Seatbelt
  already exists in `nd7-core`, so shipping Linux (Landlock/seccomp) later
  keeps the first slice focused.

### Consequences
- The repository will gain a Swift macOS app (`apps/macos/`) and a pinned
  `libghostty` build alongside the Rust crates.
- Spike S2 (driving a `libghostty` surface from a server-owned PTY over a
  socket) is the primary gating risk and must run first.
- Technical implementation choices outlined in [rex/first-five.md](rex/first-five.md)
  (`nd7d` binary, `tokio` confined to `nd7d`, wire framing, Cargo workspace
  layout) remain **proposed** and will receive their own ADRs once settled.
- ADR-0003 continues to hold for `nd7 record` and the CLI (plain blocking `std`
  I/O, no async runtime on the hook path).

## ADR-0009: Our own terminal core and renderer in Rust (libnd7term, nd7-render); Swift shell on macOS

- Date: 2026-12-12
- Status: accepted; supersedes the client clause of ADR-0008; libnd7term's location refined by ADR-0010

### Context
ADR-0008 chose a native macOS attach client built with Swift and `libghostty`.
`libghostty` is written in Zig, its embedding API is not promised stable, and it
was uncertain whether a `libghostty` surface could be fed bytes from a socket
rather than a local PTY (spike S2 as originally planned). Depending on it also
adds the Zig toolchain and a terminal emulator we do not control, while `nd7d`
already needs an emulator on the server for `capture` and attach snapshots. The
owner wants to build the UI ourselves and own the terminal core in Rust.

### Decision
1. **libnd7term** (proposed Cargo package name `nd7term`): a headless VT core in
   Rust, Rust-native in design and modelled on Ghostty's terminal architecture,
   validated against Ghostty's behaviour and `vttest`/`esctest`, keeping
   Ghostty's MIT attribution wherever code is translated. Shared by `nd7d` and
   clients (see [rex/libnd7term.md](rex/libnd7term.md)).
2. **`nd7-render`**: a separate Rust crate providing the GPU renderer and font
   stack behind a C ABI, used by clients only.
3. **macOS client:** a native Swift/AppKit shell we write ourselves, hosting an
   `nd7-render` Metal view.
4. **Linux client:** undecided for now; a future native shell will reuse
   `nd7-render`.
5. **No `libghostty` or Zig dependency** anywhere in our build or runtime stack.

### Alternatives considered
- **`libghostty` via C ABI (ADR-0008).** Adds a Zig build dependency, rests on
  an unstable embedding API, and has uncertain support for externally fed PTY
  streams.
- **`alacritty_terminal` / `vte` / wezterm's term crate.** Workable, but not
  designed around our snapshot/replay needs and not ours to evolve; the owner
  prefers to own the terminal core.
- **A close, file-by-file port of Ghostty's Zig code.** Tracks upstream churn
  and maps Zig idioms (`comptime`, explicit allocators) poorly onto Rust.
- **One library combining VT core, renderer, and fonts.** Would pull GPU and
  font dependencies into the headless `nd7d` server.
- **VT core only, with Swift doing all rendering (CoreText/Metal).** Nothing in
  the renderer would carry over to Linux. Permitted as a temporary stopgap for
  F5 if `nd7-render` lags behind.

### Consequences
- `libnd7term` moves onto the critical path for F1/F3 (`block.capture` and
  `0x04` attach snapshots).
- `nd7-render` moves onto the critical path for F5.
- Pre-build spikes S1 and S2 change to cover `libnd7term` design and the
  Swift ↔ Rust rendering boundary (see [rex/first-five.md](rex/first-five.md)).
- Scope grows substantially: we now own both a terminal emulator and a GPU text
  renderer.
- F5's user-facing feature scope is unchanged.
- ADR-0003 is unaffected: `libnd7term` performs no I/O and introduces no async
  runtime.

## ADR-0010: libnd7term lives in its own repository

- Date: 2026-12-12
- Status: accepted; refines ADR-0009

### Context
ADR-0009 proposed placing `libnd7term` at `crates/nd7term` inside `nd7-core`'s
Cargo workspace. The owner chose to give `libnd7term` its own repository so the
VT core can evolve independently of the multiplexer.

### Decision
`libnd7term` lives in a separate repository (`libnd7term`, Cargo package
`nd7term`), started at `~/code/nd7/libnd7term`, next to `nd7-core`, with no
remote yet. `nd7-core` consumes it as a path dependency (`../libnd7term`)
during local development and as a git dependency once a remote exists. Its
design, plan, and decision log now live in that repository (`docs/DESIGN.md`,
`docs/PLAN.md`, `docs/DECISIONS.md`). `nd7-render` remains planned within
`nd7-core`.

### Alternatives considered
- **Workspace member at `crates/nd7term` inside `nd7-core`.** Lost because it
  couples release cadence and pulls terminal conformance harnesses, fuzz
  corpora, and benchmarks into `nd7-core`.

### Consequences
- Cross-repo versions must be pinned between `nd7-core` and `libnd7term`.
- `docs/rex/libnd7term.md` in `nd7-core` becomes a pointer to the external
  repository while retaining the `nd7-render` design section.

## ADR-0011: `nd7-render` uses `wgpu`, `swash` + `fontdb` (lazy `mmap`), and an opaque `cbindgen` C ABI

- Date: 2026-12-14
- Status: accepted

### Context
ADR-0009 chose to build `nd7-render` in Rust behind a C ABI consumed by the
native Swift/AppKit macOS shell (`apps/macos/`) and future Linux shells. Spike
S2 ([docs/spikes/2026-12-14-S2-rendering.md](spikes/2026-12-14-S2-rendering.md))
prototyped and benchmarked the full Swift/AppKit ↔ `CAMetalLayer` ↔ `nd7-render`
↔ `libnd7term` stack against a live POSIX PTY on Apple Silicon (M1 Pro):

- End-to-end keystroke-to-present latency (200 real PTY + `CAMetalLayer`
  round-trips): **p50 = 0.455 ms**, p95 = 1.688 ms, p99 = 5.493 ms (well under
  the 10 ms p50 target).
- Full 80×24 256-color SGR frame: 90 µs CPU scene build, 1.54 ms total GPU
  wait; packed 200×62 (12,400-cell) truecolor grid: 489 µs CPU, 2.05 ms total.
- Clean-frame O(1) skip: 15.9 ns/call.
- Warm startup → first frame: 182.7 ms (464 ms cold Metal PSO compile); RSS:
  75.4 MB; final dead-stripped Swift executable: 7.0 MB (`Nd7Render.xcframework`
  unstripped static archive: 38 MB).

### Decision
1. **Workspace layout:** Convert `nd7-core`'s root `Cargo.toml` into a Cargo
   workspace (`default-members = ["."]`, adding `crates/nd7-render` as a
   `staticlib` + `rlib` depending on `nd7term` pinned to `libnd7term` git
   revision). Root `nd7` and `nd7-exec` keep ADR-0003's zero-async blocking
   `std` I/O.
2. **GPU backend:** Use **`wgpu`** (`metal` + `wgsl` on macOS attaching directly
   to `CAMetalLayer` via `CoreAnimationLayer`; Vulkan on Linux) with a single
   render pass and two instanced draw calls (rectangles + dual-atlas glyphs).
3. **Font and shaping stack:** Use **`swash` + `fontdb`** with **`memmap2`**
   and lazy fallback loading (only primary monospace faces at startup; emoji,
   symbol, and CJK `.ttc` collections `mmap`-ed lazily on first non-ASCII miss)
   feeding dual dynamic shelf-packed atlases (`R8Unorm` mask + `Rgba8UnormSrgb`
   color emoji).
4. **C ABI and macOS packaging:** Expose a minimal opaque `Nd7Surface` C ABI in
   `crates/nd7-render/src/ffi.rs` using `#[repr(C)]` enums (`prefix_with_name`)
   generated via `cbindgen` in `build.rs` (`include/nd7_render.h` +
   `include/module.modulemap`), packaged into `Nd7Render.xcframework` by
   `scripts/build-macos-xcframework.sh` and consumed by `apps/macos/` (SwiftPM).
   OSC 52 clipboard reads remain denied by default across the ABI boundary.

### Alternatives considered
- **Direct `metal` crate + `.metallib` on macOS.** Would cut ~150–300 ms from
  cold shader compilation and shrink the static archive, but forfeits Linux
  renderer portability and forces maintaining a second Vulkan backend later.
  `wgpu` already delivers 0.455 ms p50 keystroke latency and 480+ FPS at 200×62.
- **CoreText on macOS for font discovery and rasterization.** Faster to wire for
  macOS-only ligatures/emoji, but none of the font/shaping pipeline carries over
  to Linux; `swash` + `fontdb` handles Apple Color Emoji (`sbix`) and Linux
  fonts with one pure-Rust implementation.
- **`cosmic-text` for terminal layout.** Built for multi-paragraph rich text
  reflow rather than fixed monospace terminal cells; direct `swash` + `fontdb`
  keeps ASCII lookup O(1) and gives direct control over lazy `mmap` fallback
  loading (which saved ~250 MB RSS and ~1.2 s startup over eager font reads).

### Consequences
- Easier: one cross-platform Rust renderer and font stack serves both macOS
  (`apps/macos/`) and future Linux clients; `cargo fmt`, `clippy`, and headless
  tests run on both `ubuntu-latest` and `macos-latest` CI.
- Harder: cold launch pays ~150–440 ms for `wgpu`/Naga WGSL→MSL shader
  compilation, and `libnd7_render.a` adds ~38 MB to intermediate build artifacts
  (~7 MB in the linked macOS app).
- Must revisit: if cold-start time becomes noticeable, add `wgpu` pipeline
  caching or cached MSL; add `NSTextInputClient` IME composition and multi-cell
  programming ligature shaping as F5 matures.

## ADR-0012: Identify the owner by socket, not by peer introspection

- Date: 2026-12-14
- Status: accepted; refines F4 in ADR-0008

### Context
F4 in [rex/first-five.md](rex/first-five.md) identified the owner principal by
introspecting the peer of a single socket: `getpeereid` for the UID,
`LOCAL_PEERPID` for the pid, and `sandbox_check(peer_pid, NULL, 0) == 0` to
prove the peer was not Seatbelt-confined, with spike S3 to verify the chain and
`LOCAL_PEERTOKEN` as a candidate cure for pid reuse. That chain re-derives a
boundary we already have. `sandbox_check` is absent from Apple's public SDK
headers, the pid is resolved only after the connection is open, and every step
needs an impersonation argument.

Seatbelt filters Unix-socket connects by path, so the kernel can answer "is this
peer confined?" before the connection exists. `src/policy.rs` already leans on
that: a confined block may reach gpg-agent's restricted `S.gpg-agent.extra`
socket but not its main socket.

### Decision
`nd7d` listens on two Unix sockets in `~/.nd7/run/` (mode `0700`), both mode
`0600`:

- `~/.nd7/run/owner.sock` carries the owner principal and grants full access.
  Neither `render_floor()` nor `render_policy()` allows connecting to it: both
  are `(deny default)`, and both additionally end with an explicit
  `(deny network-outbound (literal "<owner.sock>"))` so that a later broad allow
  rule — a subpath over `~/.nd7/run`, say — cannot open it by accident, since
  the last matching SBPL rule wins. A successful `connect()` is therefore kernel
  proof that the peer is not confined. `nd7d` still checks that `getpeereid`
  reports its own UID.
- `~/.nd7/run/nd7d.sock` carries block principals and keeps its current name.
  Blocks reach it through the control-socket allow rule they already have. Every
  connection must present a valid `ND7_TOKEN`, and `nd7d` keeps verifying that
  the peer's pid descends from that block's root pid. The same UID check
  applies.

Control and data connections follow the same split: owner clients use
`owner.sock` for both, blocks use `nd7d.sock` for both. Blocks cannot write
under `~/.nd7`, so neither socket can be replaced or shadowed. The `nd7` CLI
connects to `nd7d.sock` with the token when `ND7_TOKEN` is set and to
`owner.sock` otherwise; `EPERM` from `owner.sock` means it is running inside a
sandboxed block without a token, which it reports before exiting `5`. The macOS
app (F5) connects to `owner.sock`. Owner actions — `--no-sandbox`, `nd7 grant`,
`policy.allow` and `policy.deny` — are accepted on `owner.sock` only.

An unconfined process with the user's UID gains nothing by reaching
`owner.sock`: it can already read the user's files or kill `nd7d`. The socket
only has to keep confined processes out.

### Alternatives considered
- **Peer introspection via `sandbox_check` (the original F4 plan).** Rebuilds
  the sandbox boundary after the connection is open, on an API Apple does not
  publish in its SDK headers, and leaves both a pid-reuse race on owner identity
  and an impersonation argument to make.
- **An owner secret file under `~/.nd7` that the floor denies reading.** Works,
  but adds a secret on disk to create, protect, and rotate, and still rests on
  the floor denying the read: the same trust boundary with more moving parts.
- **One socket with tokens for everyone, the owner included.** The owner's token
  then has to live somewhere confined processes cannot read, which reduces to
  the secret file above.

### Consequences
- The data connection no longer needs a ticket. Every connection now
  authenticates itself, so a client attaches with a `data.attach` frame on a
  fresh connection to the socket it already uses for control, and `data.connect`
  disappears from the method set.
- Spike S3 shrinks from a parallel research spike to a verification checklist of
  about an hour, run before F4: confined processes, their descendants, and
  processes they `exec` all get `EPERM` on `owner.sock`; no unconfined helper
  reachable through `open`, `launchd`/`launchctl`, or `osascript` will connect
  on a block's behalf, and F2's `open` broker must not become one; a descriptor
  for `owner.sock` can only arrive from a process that is already
  owner-equivalent; and a block cannot read another block's environment, which
  is where `ND7_TOKEN` lives.
- The pid-reuse question (`LOCAL_PEERTOKEN` audit token vs. `LOCAL_PEERPID` plus
  process start time) no longer gates owner identity. It stays open as hardening
  for the block socket's descendant check.
- F4's principal model, F5's connection, and F2's profile text in
  [rex/first-five.md](rex/first-five.md) change accordingly.
- F1 gains a second listener. F2 adds the explicit deny rule to both profiles,
  with a test.

## ADR-0013: Blocks run allow-all with two deny rules until the sandbox tightens

- Date: 2026-12-14
- Status: accepted; defers most of F2 in ADR-0008, keeps ADR-0012's owner-socket deny

### Context
F2 in [rex/first-five.md](rex/first-five.md) gives every block the whole of
ADR-0007: `render_floor()` with a project write root, the `nd7-exec`
trampoline, a per-block sandbox directory, per-block `ssh-agent` and `open`
brokers, and live widening through `nd7 allow`/`deny`. That is ADR-0007 rebuilt
inside a daemon that does not exist yet, and it stands between us and a working
multiplexer: F1 has no server, F3 has no CLI, F5 has no client.

Two rules cannot wait for it. ADR-0012 rests the owner principal on the kernel
refusing a confined process's `connect()` to `owner.sock`; without that refusal
any agent in a block is the owner, free to approve its own requests, capture any
pane, and spawn with `--no-sandbox`. And a block that can write under `~/.nd7`
can delete `owner.sock` and bind its own socket in its place, so the macOS app
talks to the agent without knowing it; it can also rewrite `nd7d`'s state.

### Decision
Until the sandbox tightens, `nd7d` spawns every block under this profile:

```scheme
(version 1)
(allow default)
(deny network-outbound (literal "<home>/.nd7/run/owner.sock"))
(deny file-write* (subpath "<home>/.nd7"))
```

`<home>` is resolved from `session::home()` (passwd), never `$HOME`, as in the
existing profiles. A block is still sandboxed, because a profile is applied: a
nested `sandbox_init` inside a block still fails with `EPERM`, so `nd7 run`
inside a block keeps execing the program with agent flags only rather than
stacking a second profile. `--no-sandbox` stays owner-only, and now means no
profile at all, so such a block can reach `owner.sock`.

This covers blocks spawned by `nd7d`. `nd7 run` and its floor (ADR-0007,
`render_floor()` / `render_policy()`) are unchanged.

### Alternatives considered
- **The full `render_floor()` + `nd7-exec` trampoline from day one**, as F2 was
  originally written. Rejected for now: it front-loads the per-block brokers,
  live widening, and the trampoline before the multiplexer they confine exists.
- **Fully open, no deny rules.** Rejected: it hands the owner socket to every
  agent in a block, and lets any block replace `owner.sock` with a socket of
  its own.

### Consequences
- F1, F3, and F5 can be built against blocks that simply run. No per-block
  sandbox directory, no `Session::create_for_pid`, no per-block `ssh-agent` or
  `open` broker, and no live widening until the sandbox tightens.
- A block can write anywhere its user can, except under `~/.nd7`. The profile
  protects the owner boundary and `nd7d`'s own state, nothing else.
- Under `(allow default)` a block can read another block's environment, so
  `ND7_TOKEN` is not private between blocks. F4's descendant-pid check is what
  stops a stolen token from being used.
- F4's no-widening invariant now covers capabilities and `--no-sandbox` only:
  every block gets the same profile, so there is no creator policy to inherit.
- F5's sandbox badge shows two states, allow-all and unsandboxed, instead of
  listing a block's grants.
- S3 gains a check that writes under `~/.nd7` fail with `EPERM`; its remaining
  checks (unconfined helpers, descriptor passing, reading another block's
  environment) wait for the tightening.
- Must revisit: when blocks run untrusted agents unattended, or before F6,
  whichever comes first. F6 has nothing to request while blocks are allow-all.
  Tightening means moving blocks onto `render_floor()` plus `nd7-exec`, and
  ADR-0012's `owner.sock` deny rule then goes into those profiles as it already
  specifies.
