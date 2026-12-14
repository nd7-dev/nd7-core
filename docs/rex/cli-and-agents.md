# Rex CLI and Agent Integration

Source: Rex docs (`https://www.superlogical.com/rex/docs/reference/cli`, `https://www.superlogical.com/rex/docs/automate/cli`, `https://www.superlogical.com/rex/docs/automate/shell-scripting`, `https://www.superlogical.com/rex/docs/automate/agent-skill`, `https://www.superlogical.com/rex/docs/community/community-mcp`) as read on 2026-12-12 (Rex server build 2275 installed locally); facts may have changed.

## CLI design principles

### Context environment variables

Rex sets these variables in every terminal it opens (or honors them when set externally):

| Variable | Role |
| --- | --- |
| `REX_BLOCK` | Full ID (`block:<uuid>`) of the terminal's own block. |
| `REX_SERVER` | Address of the server running the terminal (default for `-S`). |
| `REX_BIN_DIR` | Directory holding the server's own `rex` binary; prepended to `PATH` so CLI and server versions match. |
| `REX_CLIENT` | Default for `-C/--client`. |
| `REX_SESSION` | Fallback session for `session inspect/rename/move` when `REX_BLOCK` is unset. |
| `REX_APP` | Path to the local GUI app (set by official clients). |
| `REX_CONFIG` | Path to `init.lua` (must be set in the server's environment). |
| `REX_BROWSER` | Set to `off` in the server env to stop setting `BROWSER=rex-open` in terminals. |
| `REX_TERM` | Overrides `TERM` (default `xterm-rex` where safe, else `xterm-256color`). |
| `REX_RUNTIME_DIR` | Runtime root for the login server / personal socket override. |
| `REX_AUTOSTART` | Set to `0` to disable automatic starting of a local server. |
| `SSH_AUTH_SOCK` | Per-terminal forwarded SSH agent socket. |

### Target resolution and flags

- **Target flags:** `-s/--session`, `-w/--window`, `-b/--block`, `-C/--client`, `-S/--server` (host label from `rex hosts` or address; anything with a port is always an address).
- **Default resolution when omitted:**
  - Block: `REX_BLOCK` (if live), otherwise the focused block of the default window.
  - Session: session containing `REX_BLOCK`, then `REX_SESSION`, then the sole session if only one exists.
  - Anywhere a session is expected, passing a full `block:<uuid>` resolves to that block's session (`-s "$REX_BLOCK"`).
- **Match precedence:** full ID → case-insensitive label → 1-based position (tab order for windows) → ID suffix (≥4 hex chars). Ambiguity changes nothing, lists candidates, and exits `3`.
- **Atomic multi-target resolution:** destructive commands like `rex kill` and `rex swap` resolve every target before acting so a typo changes nothing.

### Server discovery and global options

- Server resolution: `-S` / `REX_SERVER`, otherwise the local Unix socket (mode `0600`) or Windows named pipe. `--autostart` (default `true`) starts a missing local server.
- Global options: `--autostart`, `-C`, `--color auto|always|never`, `-S`, `--timeout` (default `10s`, per connection/non-streaming request), `-v` (repeatable).
- Commands after `--` run in the login shell's environment without interactive rc files; `--interactive` loads rc files, `--shell SHELL` picks another shell, `--shell=none` execs directly. `--env NAME[=VALUE]` is repeatable and persisted with the terminal ("not for secrets"). JSON inputs accept inline JSON, `@file`, or `-` (stdin).

### Output modes and exit codes

- Default output is human-readable tables. `--json` emits stable JSON with full IDs; `-q/--quiet` prints IDs only; `--short` (default `true`) prints 6-char suffixes.
- `api call` and `block call` pretty-print JSON on a TTY and emit compact single-line JSON when piped. `events --json` emits NDJSON flushed after every event.

| Exit code | Meaning |
| --- | --- |
| `0` | Success |
| `1` | Failure (including `wait --for` timeout) |
| `2` | Invalid command line |
| `3` | Target not found or ambiguous (also `forward new` when its session is destroyed) |
| `4` | Server unreachable (also `server stop --if-idle` on an old server) |
| `130` | Interrupted |

`rex wait`, `rex run --wait`, and `rex split --wait` return the child process's exit code (mod 256) instead, even if it collides with Rex's own codes.

## Command catalog

### Common commands
- `rex new [LABEL] [-- CMD]` — create session with one window/terminal (`-c/--cwd`, `--keep-open`, `--shell`, `--interactive`, `--env`, `--window LABEL`, `--json`).
- `rex ls` — list sessions (`--json`, `-q`, `--short`).
- `rex run [flags] -- CMD` — run command in a new block, in a new window by default (`--split right|left|above|below`, `--ratio PCT`, `-b`, `-s`, `-w`, `-c`, `--keep-open`, `--shell`, `--interactive`, `--env`, `--label`, `--focus`, `--json`, `--wait`).
- `rex split [flags] [-- CMD]` — split focused block (right by default); same flags as `run`.
- `rex do (ACTION|SCRIPT|-e CODE) [K=V...]` — perform a config/client/block action or run a Lua script (`--args JSON|@F|-`, `-s`, `-b`, `-C`, `--origin`, `-e/--eval`, `-a/--action`, `--all`, `--for DURATION`, `--fail-fast`, `--json`).
- `rex send [TEXT]` — send raw text (no newline) or read stdin; `--submit` pastes and presses Enter atomically after stripping one trailing newline (`-b`, `-s`, `-w`).
- `rex send-key KEY...` — send keys in keybinding syntax (`ctrl+c`, `[Slash]`; `--action press|release|repeat`, `-b`, `-s`, `-w`).
- `rex capture` — print screen and scrollback (~64 MiB) (`--format text|html|vt`, `--trim`, `--unwrap`, `-b`, `-s`, `-w`).
- `rex kill SESSION...` — destroy sessions and all programs inside them.
- `rex open URL|FILE...` — open URL or file on the client machine (also installed as `rex-open`); automatically forwards localhost links including OAuth redirect ports (`--client`, `-v`).
- `rex app [FOLDER]` — launch the local GUI app (`-v`).
- `rex cp [-r] SRC... DEST` — atomic scp-style file copy to/from a server (`:path` or `label:path`) via an fs block (`-r`, `--progress`, `-s`; disabled under `--no-fs`).
- `rex forward new (-L|-R) spec...` — foreground TCP/Unix port forward via a tunnel block; auto-reconnects (`-s`).
- `rex forward open (URL|[host:]port|BLOCK)` — local forward and open in `$BROWSER`; given a terminal block, discovers its listening port (`-b/--bind`, `-p/--port`, `-s`, `--url-only`).
- `rex forward share (URL|[host:]port)` — remote forward from server to local target (`--bind`, `--port`, `-s`).
- `rex forward ssh-agent` — forward local SSH agent to all terminals in a session, including already-open ones; newest wins (`--agent PATH`, `-s`).
- `rex forward ls` — list forwards with state `active`, `away`, or `orphaned` (`-s`, `-A/--all`, `--json`, `-q`, `--short`).
- `rex forward close [ID...]` — close forwards (`-s`, `--orphaned`, `--all`).

### Layout commands
- `rex focus TARGET|left|right|up|down|next|prev` (`-s`, `-w`, `--wrap`).
- `rex zoom [BLOCK]` (`-b`, `-s`, `-w`, `--on`, `--off`).
- `rex move [BLOCK] DIRECTION ANCHOR` (`--ratio 1-99`, `-s`, `-w`).
- `rex swap BLOCK OTHER` (`-s`, `-w`).
- `rex resize [BLOCK]` (flags not documented in `reference_cli.md`).

### Resource commands
- `rex session new|ls|inspect [S]|rename [S] LABEL|move [S] (--before|--after|--index N)|kill S...`.
- `rex window new|ls|inspect [W]|focus [W|next|prev]|move [W] (--before|--after|--index|--to SESSION) [--focus]|rename [W] LABEL|close W...`.
- `rex block new FLAVOR` (flags undocumented), `ls`, `inspect [B]` (`--json` includes method schemas), `focus [B]`, `types`, `send`, `send-key`, `capture`, `zoom`, `move`, `swap`, `stream BLOCK [DATA_REF]` (undocumented), `call METHOD [ARGS]`, `rename [B] LABEL`, `close B...`.
- `rex client ls` (`-s`, `--all` includes CLI clients, `--json`, `-q`, `--short`), `inspect [CLIENT]`.

### Automation commands
- `rex events` — stream events (`-s`, `--all`, `--json`).
- `rex wait TARGET` — wait for a block, window, or session to exit (`-s`, `-w`, `--for DURATION`, `--json`).
- `rex api call METHOD [ARGS]`, `rex api list` (`-q`, `--json`), `rex api describe METHOD` (`--json`).
- `rex actions` — list server actions, or client actions with `-C` (`--json`).

### Server and host management
- `rex server run` — foreground server (`--listen`, `--extra-listen`, `--socket-mode`, `--allow-anonymous`, `--tailnet-allow-identified`, `--tailscaled-socket`, `--tailscale-allow-tailnet-members`, `--websocket-origin-pattern`, `--tailscale*`, `--block-dir`, `--block-plugin-reload`, `--state-dir`, `--restore`, `--no-fs`, `--config`, `--exit-empty`, `--max-sessions 64`, `--max-blocks 1024`, `--max-windows 64`, `--max-panes 64`, `--log-format`, `--log-level`, `--log-max-size`).
- `rex server start` — detached persistent server (same flags + `--env`, `--elevated`, `--json`).
- `rex server status`, `rex server device-policy`, `rex server logs` (`--follow`, `-n 200`, `--all`), `rex server stop` (`--discard`, `--if-idle`, `--state-dir`; local only).
- `rex server tailscale on|off|logout|login|rename NAME|pair` (auth key accepted only via `--auth-key-file`, never as a CLI flag).
- `rex server install|uninstall [ssh://USER@HOST:PORT] [-- SERVER-FLAGS]` (`--user`, `--package`, `--label`, `--channel stable|preview|snapshot`, `--yes`, `--json`).
- `rex config check [PATH]`, `rex config reload` (local socket only), `rex keymap` (`--request FILE`, `--json`).
- `rex login-server` — root multi-user broker (`--listen`, `--extra-listen`, `--accounts`, `--runtime-root`, `--pam`, `--pam-service`, `--allow-anonymous`, `--tailscaled-socket`, `--log-format`).
- `rex hosts [list]|add LABEL ENDPOINT...|edit LABEL|remove LABEL|check [LABEL...]`.
- `rex whoami` (`--json`).
- `rex pair` / `rex pair remove` (mentioned in passing).

### Other commands
- `rex completion bash|zsh|fish|powershell|nu`.
- `rex terminfo status|setup|remove|show`, `rex terminfo host install|forget|ls`.
- `rex skill status|setup|remove|show`.
- `rex microphone status|send FILE [--wait]|install [--from]|access` (virtual 16 kHz mono s16 mic).
- `rex speaker status|record FILE [--duration 10s]`.
- `rex version`, `rex help [cmd]`.

## Shell scripting patterns

- **Save IDs:** `block=$(rex split --json -- htop | jq -r '.block_ids[0]')`, or assign `--label`.
- **Non-intrusive background panes:** `rex run -s api --label logs --focus=false -- tail -f app.log`.
- **Atomic submission:** `rex send --submit` pastes and presses Enter atomically (important for coding-agent TUIs that treat multi-line input as paste).
- **Wait and inspect:** combine `--keep-open` with `rex wait "$block"` or `rex wait --for 10m "$block"` so failed output remains visible.
- **No built-in `wait-for-text`:** waiting for a prompt or "listening" line requires polling `rex capture --trim` (inferred from the agent examples) or reacting to `rex events --json` / Lua `rex.on`. Alternate-screen TUIs only return the visible screen in `capture`.

## Agent skill

`rex skill setup` (or "Install Rex for Agents" in the Mac app) installs two things idempotently for Claude Code, Codex, OpenCode, and Pi:

1. **Skill stub:** placed in `~/.claude/skills/rex` (Claude Code) and `~/.agents/skills/rex` (Codex, OpenCode, Pi). The stub instructs the agent to run `rex __internal skill` (or `rex skill show`), so upgrading Rex updates the agent guide automatically.
2. **SessionStart hook:** installed into `~/.claude/settings.json` (Claude Code) and `~/.codex/hooks.json` (Codex; requires user approval via `/hooks`). OpenCode and Pi have no hook. The hook informs the agent of its Rex session/block context and (for Claude Code) reports Program Resume state.

Options: `--agent claude|codex|opencode|pi`, `--project` (repo-local), `--dry-run`, `--force` (overwrite foreign `rex` skill), `--session-naming` (off by default), `--json`. `rex skill status` classifies each item as `current`, `outdated`, `missing`, `foreign`, `unreadable`, or `unsupported`. `rex skill remove` removes only Rex-installed entries.

Agent targeting conventions: "here" / "beside you" means the agent's `REX_BLOCK` session; "the focused pane" means the user's focused pane; explicit names win; outside Rex, the agent runs `rex ls` and asks if ambiguous.

## Community MCP

Superlogical runs a read-only MCP server (gated by Discord OAuth for Rex Discord members) that searches Rex docs, `#changelog`, and Discord threads. It does not control terminals. The docs suggest naming it `superlogical` rather than `rex` to avoid colliding with the CLI/skill.

## Security observations

- **Ambient full access from every pane:** every process inside a Rex terminal inherits `REX_SERVER` and has `rex` on `PATH`. Because Rex has no per-block authorization, an AI agent (or any compromised process) in one pane can:
  - read up to 64 MiB of scrollback from any other pane in any session (`rex capture`),
  - inject arbitrary keystrokes into any other pane (`rex send`, `rex send-key`, `rex block call write`),
  - kill or close any session/window/block,
  - run arbitrary server API calls (`rex api call`),
  - run Lua scripts (`rex do`) or drive the GUI if Remote Control is enabled,
  - copy files (`rex cp`, unless `--no-fs`), inject virtual microphone audio, or record speaker audio.
- **Gates that do exist:** GUI actions require "Remote Control" enabled in app settings; `config reload` is local-socket only; `server stop` refuses remote servers; `--no-fs` disables `rex cp`; device policy can lock remote features; Tailscale auth keys are file/stdin only; the agent skill asks agents (by convention only, not enforcement) to close only blocks they created.
