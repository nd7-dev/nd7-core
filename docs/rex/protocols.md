# Rex Protocols, Session Restore, and Block Plugins

Source: Rex docs (`https://www.superlogical.com/rex/docs/build/program-status`, `https://www.superlogical.com/rex/docs/build/program-resume`, `https://www.superlogical.com/rex/docs/customize/resume-rules`, `https://www.superlogical.com/rex/docs/features/session-restore`) as read on 2026-12-12 (Rex server build 2275 installed locally); facts may have changed.

## Program Status Protocol (OSC 7501)

Spec revision 0.4 (2026-10-10). Presented as a terminal-agnostic protocol for programs to report execution state.

### Wire format

```text
OSC 7501 ; pairs ST        # report
OSC 7501 ; ? ST            # feature detection
pairs := pair (":" pair)*
pair  := key "=" value     # key := [a-z]+ ; value := [A-Za-z0-9_.,+/=-]*
```

- `OSC` = `ESC ]` (`0x1B 0x5D`); `ST` = `ESC \` (`0x1B 0x5C`) or `BEL` (`0x07`).
- Whitespace around keys/values is trimmed. Malformed pairs are skipped; unknown keys MUST be ignored; duplicate keys take the last value.
- Free-text keys (`msg`, `title`) are standard base64 of UTF-8 (padding optional). Decoded text MUST NOT contain control characters (`U+0000`–`U+001F`, `U+007F`, `U+0080`–`U+009F`).
- Validation is all-or-nothing: exceeding any limit, invalid base64, or a control character discards the whole report without touching existing records.

### Records, states, and keys

- Each terminal maintains a map of records keyed by `id` (`segment ("/" segment)*`, `segment := [A-Za-z0-9_.+-]{1,32}`). Omitting `id` addresses the root record. An invalid `id` discards the report (never falls back to root).
- Each report replaces its addressed record completely. `/` defines parent/child hierarchy for clearing and `app` inheritance. Records belong to the terminal (unaffected by alt-screen switches; `RIS` clears all, `DECSTR` does not).

| State | Meaning | Lifetime |
| --- | --- | --- |
| `idle` | Waiting for next user instruction | Until replaced/cleared; MAY drop on exit or prompt |
| `working` | Actively running; may include `progress` | Until replaced, cleared, process exit, or next prompt (OSC 133 `A`) |
| `done` | Result ready, unseen | Survives process exit and prompt |
| `blocked` | Needs user input (`kind`, `msg`); may include `progress` | Same as `working` |
| `error` | Failed and stopped | Same as `done` |
| `clear` | Command: remove addressed record and descendants (or all if no `id`) | — |

- Missing or unknown `state` discards the report. No heartbeat is required.
- Keys: `state`, `id`, `kind` (`permission | question | auth`, valid with `blocked` only; unknown treated as absent), `progress` (`0`–`100`, valid with `working`/`blocked`), `app` (`[A-Za-z0-9_.+-]{1,32}`, inherited from nearest ancestor), `title` (b64), `msg` (b64, single line).

### Feature detection, limits, and security rules

- Query `OSC 7501 ; ? ST` → reply `OSC 7501 ; ? : states=idle,working,done,blocked,error : kinds=permission,question,auth ST`. Pair with DA1 (`CSI c`) to detect unsupported terminals.
- **Hard limits:** total sequence `4096 B`; key `16 B`; `msg` `2732 B` encoded / `2048 B` decoded; `title` `256 B` / `192 B`; `app` `32 B`; `id` `128 B` total, `32 B`/segment, 8 levels; up to `256` records/terminal (≥64 required) with LRU eviction.
- **Security:** OSC 7501 is **unauthenticated** by design; any byte stream reaching the PTY can forge status (including phishing `blocked kind=auth` messages). The spec mandates: reject control chars, never interpret text as markup, disarm bidi overrides/invisible chars outside the grid, never read records back over the PTY, identify the source terminal in UI, and rate-limit side effects (notifications, sounds).
- **How Rex displays it:** spinners/dots/progress pies on unfocused tabs, indicators in the session picker, system notifications/dock badges/sounds, and Lua events `terminal.program_status_changed` / `terminal.program_status_removed`. How Claude Code or Codex emit 7501 is not documented in these pages (inferred: via Rex hooks or native agent output).

## Program Resume Protocol (OSC 7577)

Spec revision 0.6 (2026-12-01). Allows a program to declare how to restart itself after a server restart.

### Wire format and keys

```text
OSC 7577 ; body ST
body := pair (":" pair)* ":mac=" hex       # hex := [0-9a-f]{64}
```

Parsing is **strict**: any malformed pair, duplicate key, invalid value, missing required key, size violation, bad base64, invalid UTF-8, or control character fails the report.

- `pid` (`[1-9][0-9]*`, required): owning process (may be a parent when a hook/wrapper reports).
- `time` (Unix epoch seconds, required).
- `mac` (required, MUST be last).
- `argv`: comma-separated base64 arguments (required unless `clear=1`). First element must be a bare name (no `/`, `\`, drive letter, or leading `-`) or an absolute path; relative paths are rejected.
- `cwd`: base64 absolute path.
- `clear=1`: mutually exclusive with `argv`.
- `need=k1,k2`: terminal MUST reject if any named key is unimplemented.
- **No environment variables** can be reported (deliberately omitted to avoid stale/secret values).

### Authentication (`OSC7577_TOKEN` and MAC)

- `OSC7577_TOKEN` is placed only in the first process spawned on each PTY: 22–64 chars of `[A-Za-z0-9_-]`, CSPRNG (≥128 bits), fresh per pane and per start, never inherited across nested multiplexers, never exposed via API. Its presence is the entire feature-detection mechanism.
- `mac = hex(SHA-256(body_before_mac || ":" || TOKEN))` — plain SHA-256 with the token appended last (prevents length extension and lets shell scripts hash via `sha256sum`/`shasum` on stdin without exposing the token in `argv`).
- **Published test vector** (token `dummy-token-replace-me`):
  - Body: `pid=74877:time=1795543200:clear=1`
  - Preimage: `pid=74877:time=1795543200:clear=1:dummy-token-replace-me`
  - `mac`: `c30603369f98fef581a4098be889175b0c74f0641e49f8b25f4326cb38f97c93`
  - Additional vectors in the spec cover `nvim`, `lazygit`, and `resume-wrap`.
- **Verification order:** verify `mac` and `time` (±60 s clock window; monotonically non-decreasing per `pid`) before decoding any other key.
- **Ignored vs. rejected:**
  - *Ignored* (no state change): bad/missing `mac`, `mac` not last, out-of-window or backwards `time`, truncated/oversized sequence.
  - *Rejected* (after `mac` and `time` pass): **clears all records for that owner `pid`** (relative path, both `argv` and `clear`, unsupported `need`, etc.).
  - Unauthenticated escape sequences (`RIS`, `DECSTR`, alt-screen, OSC 133) MUST NOT affect resume records.
- **PID validation & lifetime:** verify `pid` is alive, same UID, controlling TTY matches the PTY, descendant of initial process; track process start time against PID reuse; clear record ~2 s after owner exits on its own (grace window protects logout/shutdown races).
- **Minimum limits:** terminal MUST accept total length ≥ 2048 B and `argv` ≥ 64 elements.
- **Restoring rules:** prefer ancestor over descendant; run inside interactive shell at first prompt with literal argv (never shell-interpolated; pass via single-use file, preventing function/builtin shadowing); discard if UID differs; never retry a failed resume. `cwd` precedence: `cwd` key → OS cwd at accept time → OSC 7 (opt-in only, unauthenticated) → default dir; if explicit `cwd` is gone, do not resume.

## Resume rules (`init.lua`)

Rex trusts **rules**, not raw OSC 7577 reports. A program resumes only if (a) it reported via OSC 7577 AND matches a `resume.trust.<name>` rule, or (b) a `detect = true` rule matches the foreground process.

- **Rule fields:**
  - `command`: list where element 1 is a program name, list of names, or absolute path, and later elements are literals, string lists, or matchers (`rex.match.uuid`, `rex.match.id`, `rex.match.name`, `rex.match.under(dir)`, `rex.match.any` in `detect` rules only).
  - `flags`: map of flag → `"keep" | "drop" | "refuse" | false` (with optional `values = 1 | "optional" | "many" | "none"`). Positionals (e.g. prompts) and anything after `--` are never kept. Any unlisted flag fails with `flag_not_listed`.
  - `dir`: allowed directory prefix(es).
  - `except`: disallowed subcommand words (requires `flags`).
  - `detect = true` (plus optional `run = {...}`): foreground-process detection without OSC 7577.
- **Command reconstruction:** Rex inspects the process's actual launch argv (via `sysctl KERN_PROCARGS2` on macOS — inferred), verifies the running binary matches the command, and rebuilds the resumed command from the rule plus kept flags.
- **Built-in rules** (disable all with `rex.set("resume.defaults", false)`):

| Rule | Command pattern | Built-in flags | Reports today? |
| --- | --- | --- | --- |
| `claude` | `claude --resume <uuid>` | 44 kept / 12 dropped (`--print` refuses) | Yes (via Rex's hook) |
| `codex` | `codex resume <uuid>` | none | No |
| `copilot` | `copilot --resume <uuid>` | 57 kept / 10 dropped | No |
| `crush` | `crush --session <uuid>` | 8 kept / 6 dropped | No |
| `gemini` | `gemini --resume <uuid>` | 20 kept / 8 dropped | No |
| `opencode` | `opencode --session <id>` | none | No |
| `pi` | `pi --session <uuid>` | none | Yes (after 1.6.1, native) |

Note: built-in rules **keep** `--dangerously-skip-permissions` and `--yolo` by default unless overridden to `"drop"` or `false`.

- **`untrusted_reason` values** (from `rex block call -b "$REX_BLOCK" program_resume_records`): `no_rule`, `dir_not_allowed`, `flag_not_listed`, `flag_value`, `word_excepted`, `extra_argument`, `flags_differ`, `program_differs`, `program_not_found`, `program_in_dir`, `wrapped`, `launch_unreadable`, `config_incomplete`.
- **Server log `reason` values** (logs program name, never the command): `not_trusted`, `settings_incomplete`, `dir_gone`, `program_gone`, `program_unusable`, `already_tried`, `shell_unsupported`, `program_resume_off`, `unknown_source`.

## Session restore

- **Client restart:** server stays up; clients reconnect with full live terminals and history.
- **Server restart:** restores sessions, tabs, panes, labels, and cwds. Each pane starts either a trusted OSC 7577 program, a `detect`-matched program, or a fresh shell in the last cwd. Whether terminal scrollback survives a *server* restart is not documented. Environment variables are not restored (spawn-time `PATH` is tracked only for executable lookup).
- **Snapshot location:** `<state-dir>/servers/<id>/snapshot`, files mode `0600`, directories `0700`:

| Server | State directory |
| --- | --- |
| Personal server (Linux, FreeBSD) | `~/.local/state/rex` or `$XDG_STATE_HOME/rex` |
| Personal server (macOS, Mac app) | `~/Library/Application Support/rex` |
| Windows | `%LocalAppData%\rex` |
| Shared server | `/var/lib/rex` (`/var/db/rex` on FreeBSD) |
| Custom | `--state-dir DIR` |

- **Plaintext caveat:** saved commands (including kept flags like system prompts) are stored in **plaintext** today; encryption at rest is planned.
- **Executable path resolution:** (1) absolute path reported and verified to resolve to the running binary; (2) absolute path in the trust rule; (3) bare name looked up on absolute entries of the spawn-time `PATH` (blocking relative `.` and cwd-planted binaries via `program_in_dir`). Never falls back to a bare name if the saved binary is gone.
- **When a program does not resume:** untrusted rule, incomplete `init.lua`, missing `cwd`, missing/unusable binary, already attempted once, unsupported shell (supported: `bash`, `zsh`, `fish`, `nushell`, `sh`, `ash`, `dash`, `ksh`, `mksh`, `oksh`, `pdksh`, `yash`), running as root/SYSTEM, or **`wrapped`** — running under any non-shell parent such as a sandbox. Because `nd7 run claude` wraps `claude`, Rex marks it `wrapped` and refuses to resume it so it will not drop the sandbox.
- **Controls:** `rex server run --restore=false` skips restore and save without deleting the snapshot; `rex server stop --discard` deletes saved sessions.
- **Event privacy:** `terminal.program_resume_changed` omits `command` because all listeners receive events; commands are only returned via `program_resume_records`.

## Block plugins (unpublished)

The `build/block-plugins` documentation page returned HTTP 404 (greyed out in the docs sidebar) as of 2026-12-12. Only the following structural hints appear elsewhere in the docs (inferred):

- Every block has a reverse-DNS `creator_name` (e.g. `com.superlogical.terminal`) and a `flavor` (`com.superlogical.terminal.shell`), exposing JSON-Schema-described methods (`block.method`), actions, events (`block.event`), and named data streams (`data_ref_id`).
- `rex server run` accepts `--block-dir` and `--block-plugin-reload`, and sessions emit `creator_changed` when available block kinds change.
- Implementation language, sandboxing (e.g. Wasm vs. subprocess), lifecycle, and permission model are undocumented.

## Security considerations

- **Token inheritance escape risk:** `OSC7577_TOKEN` is inherited by child processes unless explicitly scrubbed. The OSC 7577 threat model explicitly excludes lower-privileged children (sandboxes, chroots). A sandboxed child that keeps `OSC7577_TOKEN` and PTY write access could register a resume command that later executes unsandboxed as the user (subject to Rex's trust rules and `wrapped` check). Same-UID processes can also read `/proc/<pid>/environ` on Linux (or `KERN_PROCARGS2` on macOS — inferred).
- **Offline brute-force vs. replay:** `mac` is `SHA-256(body || ":" || token)`, so token entropy (≥128 bits) is critical against offline guessing from captured logs; the ±60 s window limits verbatim replay.
- **Kept flags as attack surface:** `--dangerously-skip-permissions` and `--yolo` persist across restarts by default, and kept value-taking flags (e.g. `--add-dir`, `--model`) carry caller-supplied values.
- **Status spoofing:** OSC 7501 has no authentication and can spoof `blocked kind=auth` or spam notifications.
