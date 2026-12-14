# Competitive notes

## nono

Facts below are taken from nono's public documentation as read on 2026-09-17.
Quotes are theirs. Where a page was ambiguous, that is said. This is a
comparison of documented behaviour, not a judgement of the product.

Sources:

- Product site: https://nono.sh, feature pages https://nono.sh/audit-trail
  and https://nono.sh/undo
- Audit docs: https://nono.sh/docs/cli/features/audit.md
- Rollback docs: https://nono.sh/docs/cli/features/atomic-rollbacks.md
- Enforcement internals: https://nono.sh/docs/cli/internals/seatbelt.md,
  https://nono.sh/docs/cli/internals/landlock.md,
  https://nono.sh/docs/cli/internals/overview.md
- Repository: https://github.com/nolabs-ai/nono

## What nono is

A kernel-enforced sandbox for running agents such as Claude Code, using
"Landlock (Linux) and Seatbelt (macOS)" (core overview), with composable JSON
policies for filesystem, network, credential proxying with L7 filtering, and
child sandboxes for delegated tools (README). Its starting point is
confinement.

## nono's audit trail

Per the audit docs, an audit event is "One recorded fact within that session,
such as `session_started`, `session_ended`, a capability decision, or a
supervisor-observed URL-open event." The feature page lists categories
("File reads, writes, creates, and deletes", "Network connection attempts
(allowed and denied)", "Command executions (allowed and denied)", supervisor
prompts, policy violations) and says each Merkle leaf holds "the operation
type, target, timestamp, and disposition". Note the tension: the feature page
reads like an operation log, the docs page describes decision and lifecycle
records. Either way, disposition (allowed/denied) is the central fact.

Executable identity: "Only the main executable (`argv[0]` after resolution) is
hashed. For `bash script.sh`, this commits `/bin/bash`, not `script.sh`".

Integrity: a "hash-chain head over the ordered event stream, and a Merkle root
over all recorded event leaves", committed at session end, with an optional
"keyed DSSE signature" checked by `nono audit verify`.

Storage: `$XDG_STATE_HOME/nono/audit/` with `audit-events.ndjson`
(append-only), `session.json`, optional `audit-attestation.bundle`.

CLI: `nono audit list|show|verify|cleanup`.

## nono's rollback

Per the rollback docs, nono "Takes a baseline snapshot of all files in tracked
directories before the command starts" and "Takes a final snapshot after the
command exits." Content is SHA-256 addressed and deduplicated; restore is
"atomic rename per file"; snapshots are indexed 0 (baseline) and 1 (final).
Scope is files in tracked directories, with profile and `.gitignore`
exclusions. Retention defaults: 10 sessions, 5 GB.

## Gaps we are targeting

1. **Operations, not decisions.** nono's unit of record is a policy outcome
   inside a sandbox it controls. Ours is what the agent did: every prompt,
   tool call and result now; every process, file and network operation later.
   A denied action is one row in their log; for us the interesting rows are
   the allowed ones, because that is where damage happens.

2. **Intent and effect, side by side, honestly labelled.** nono records what
   its supervisor decided. We record what the agent said (`intent:*`) and,
   later, what the kernel saw (`effect:*`), in one timeline, with the log
   stating which is which. Disagreement between the two is a finding.

3. **Per-operation undo, not per-session.** Two snapshots per session cannot
   revert the third of seven edits, and cannot tell an agent's change from a
   concurrent human one. Pre-image capture at the moment of each observed
   write can. Service and system state (reload a daemon after restoring its
   config) is out of nono's stated scope and in ours, with explicit reporting
   of what cannot be reversed.

4. **No sandbox required to get a record.** nono's trail exists only for
   commands launched through nono. Ours starts from hooks, needs no wrapper
   and no privileges, and the same log later gains kernel evidence without a
   format change. Enforcement, when we add it, is generated from recorded
   sessions rather than authored as profiles.

5. **Cross-machine sessions.** Nothing in nono's docs addresses an agent that
   SSHes elsewhere. Our `session_id` and `host` envelope fields are there for
   this from day one.

## Where nono is ahead, and what we borrow

- They enforce today; we do not, and will not for two phases.
- Their integrity story (hash chain plus Merkle root plus DSSE signature and
  `verify`) is more complete than our Phase 1 BLAKE3 chain. Our `sig` field is
  reserved for the same reason.
- Their choice of XDG state and append-only NDJSON for the raw event stream is
  sound; we make the same choice for Phase 1 independently and should not
  pretend otherwise.
- Executable-identity hashing (`argv[0]` after resolution) is a good idea for
  our effect layer and is noted for Phase 2.

---

## herdr

Facts below are taken directly from `herdr` v0.9.5 (`https://github.com/herdrdev/herdr`)
as studied on 2026-12-14. This is a technical comparison against `nd7d`, `nd7`,
`libnd7term`, and **Aim** (`aim.nd7.dev`).

### What herdr is

An open-source, agent-native terminal multiplexer written in Rust (`herdr server`
+ ratatui TUI client inside an existing host terminal), built specifically to
supervise and orchestrate 5–20 AI coding agents (Claude Code, Codex, OpenCode,
etc.). It vendors Zig's `libghostty-vt` for terminal state and focuses heavily
on attention triage, agent-to-agent CLI ergonomics, and zero-SDK manifest
plugins.

### Patterns worth adopting (planned after our first working product)

1. **5-state attention model and per-client unseen `done`:**
   - States ranked by human attention priority: **`blocked` > `working` >
     `done` (finished & unseen) > `idle` > `unknown`**, rolled up onto
     session/workspace rows in the sidebar.
   - Each attached client tracks which `completion_seq` it has seen locally,
     and startup/restore never bumps `completion_seq`, avoiding false "done"
     badges.
2. **Layered agent-state arbitration (not vendor hooks alone):**
   - Herdr arbitrates in strict order: `OSC 7501` (`ProgramStatus`) >
     screen-detected `visible_blocker` override > full-lifecycle hook > process
     tree + bounded TOML screen/OSC-title manifests with a 700 ms
     `PendingIdleConfirmation` debounce.
   - Real-world lesson: Claude Code and Codex hooks miss cancelled approval
     dialogs and `Ctrl+C` interrupts, so Herdr restricts those hooks to
     `SessionStart` identity and relies on OSC titles / bottom-region blocker
     rules for live state. ND7 already runs `nd7 record` in ~5 ms synchronous
     Rust, so we can pair `OSC 7501` in `libnd7term` with lightweight `nd7
     record` hints and `visible_blocker` rules, feeding directly into Aim's
     native `UNUserNotificationCenter` and F6 approvals.
3. **Pane-level `⌘K` switcher and stale-safe notifications:**
   - Index individual panes/agents (not only windows/tabs) with quick status
     filters (`blocked`, `done`, `working`, `unsandboxed`) and a jump-to-next-
     blocked shortcut.
   - Re-validate that a pane is still `done`/`blocked` after a short grace
     period before firing notifications, and suppress alerts when that pane is
     active and Aim is focused.
4. **Agent-to-agent CLI ergonomics:**
   - `recent-unwrapped` mode in `nd7 capture` (rejoining soft-wrapped lines
     using `libnd7term`'s wrap metadata).
   - Stall-aware prompt wait (`send --submit --wait` with a short activity
     gate that fails fast instead of hanging when a pane ignores input, plus
     pre-submission event replay so fast turns never race).
   - Bundled `SKILL.md` teaching agents `ND7_BLOCK` discovery and `--focus=false`.
5. **Wire-contract and operational discipline:**
   - Frozen SHA-256 hashes of `help.all` method schemas in CI alongside
     `#[serde(other)]` forward-compat and a fail-fast CLI version check.
   - `SocketFileIdentity` (`dev`/`ino`) verification before unlinking sockets
     on shutdown, and pausable PTY reader ownership so future zero-downtime
     `SCM_RIGHTS` live handoff can bolt on cleanly.
   - Defensive session persistence (backup corrupt state instead of
     overwriting; keep screen-history replay opt-in for secrets hygiene) and
     debug/release config & socket directory isolation.
6. **Two-tier extensibility & workspace ergonomics (post-F5):**
   - Language-agnostic `nd7-plugin.toml` + `argv` plugins over the CLI/socket
     with generational installs and `.in-use` `flock` leases (keeping Swift
     `Nd7PluginKit` for native AppKit/SwiftUI surfaces).
   - Auto Light/Dark theme pairing in `~/.config/aim/config.toml`, modal popup
     terminals (`lazygit`/scratch sheets outside the split tree), and Git
     worktree grouping in the sidebar.

### Security gaps in herdr we must not import

- **Ambient socket trust:** Herdr gives every pane full control over all other
  panes and `server.stop`. Under ADR-0012 / F4, a block on `nd7d.sock` may only
  report status or metadata for its own `ND7_BLOCK`, and plugins must declare
  and run under capability-scoped Seatbelt profiles.
- **Arbitrary `resume_argv` execution:** Allowing a pane to register arbitrary
  argv for future shell replay is a prompt-injection execution vector. ND7 must
  restrict session resume to server-side allowlisted templates keyed by
  validated `(agent, session_id)` and always respawn inside Seatbelt.
- **Input injection during reads:** Herdr's alt-screen scroll harvesting sends
  synthetic mouse-wheel input during `pane read`. In ND7, `read` (`block.capture`)
  must remain strictly passive; any input injection requires `input` capability
  and an audit record.
- **Remote OTA detection fetches:** Bundle detection manifests statically with
  optional local overrides under `~/.nd7/` (unwritable by sandboxed blocks).

### Where ND7 and Aim are already ahead

- **Kernel confinement and tamper-evident audit:** Seatbelt block profiles,
  dual-socket `owner.sock`/`nd7d.sock` split, 256-bit `ND7_TOKEN` + descendant-
  PID checks, capability grants, and BLAKE3 hash-chained `SessionLog` + E2EE
  vault shipping (herdr has none of these).
- **Pure-Rust VT core (`libnd7term`):** `#![forbid(unsafe_code)]`, zero Zig
  build chain, 972/972 parity tests, shared cleanly by `nd7d` and `nd7-render`.
- **Native Metal GPU app (`Aim.app`):** Direct `CAMetalLayer` at 7.08 ms p50
  keystroke-to-on-screen latency, isolated `harfrust` + `unicode-bidi` shaping,
  native Liquid Glass chrome, and real `UNUserNotificationCenter` actions for
  F6 — without TUI-inside-a-terminal impedance mismatch.
- **Immutable UUIDv7 IDs and ~5 ms synchronous hooks:** IDs never mutate across
  moves, and `nd7 record` runs in exec-form Rust rather than shell + Python.
