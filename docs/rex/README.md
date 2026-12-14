# Rex Research and nd7 Direction

Source: Rex docs (`https://www.superlogical.com/rex/docs/`) as read on 2026-12-12 (Rex server build 2275 installed locally); facts may have changed.

## What Rex is

Rex is a terminal application and terminal multiplexer created by Superlogical, built around the `libghostty` terminal core.

- **Server implementation:** single binary (`rex`) written in Go (per the post-quantum security doc, which notes Go's default `X25519MLKEM768` TLS key exchange). It acts as both the server and the CLI.
- **Shipped clients:** Rex for Mac and Rex for iOS (iPhone and iPad). Rex for Windows is in alpha; no Linux GUI client is shipped yet. The `rex` CLI is also a full client.
- **Server platforms:** macOS (bundled inside the Mac app), Linux (x86-64/ARM64, glibc and musl), FreeBSD (≥14.0), and Windows (personal server only, bundled with `OpenConsole.exe` for ConPTY).

## Core architecture

Rex splits interface from execution:

- **The server** owns every PTY, screen state, scrollback (about 64 MiB per terminal), layout, and session history. Sessions keep running when no client is attached, and survive app restarts with full history.
- **Clients** connect to one or more servers at once over:
  - local Unix socket (macOS/Linux/FreeBSD) or owner-only named pipe (Windows),
  - SSH (`ssh://[USER@]HOST[:PORT][/SOCKET]`, invoking the system `ssh` binary),
  - Tailscale (built-in Tailscale node, `tailnet://`, or `tailnet-serve://`),
  - plain HTTP (only with `--allow-anonymous`),
  - device pairing relays (WireGuard with pre-shared key, NAT traversal with STUN/UPnP/NAT-PMP/PCP).

## Taxonomy and IDs

Rex organizes work in a strict hierarchy:

```
server
 └── session                  group of related work (e.g. one project)
      └── window              a tab in a session
           ├── tiled layer    binary split tree of blocks
           └── floating layers (z-ordered stack, normalized bounds, normal/minimized)
                └── block     one pane (today always a terminal; internal blocks exist for fs/tunnel/audio)
```

- **IDs:** every resource has an immutable, never-reused typed UUIDv7 ID, e.g. `session:01a10cf3-2655-7e48-9b9c-43dd6612bef5`, `block:01a10d99-0c06-7795-bf67-798ce4c36a33`, `window:…`, `split:…`, `layer:…`, `client:…`.
- **Labels:** human-chosen mutable names (`≤128` chars for sessions/windows/blocks; `≤64` bytes for clients/hosts). Never used for authorization.
- **Short IDs:** trailing 6 hex digits shown in listings; resolution accepts 4–32 trailing hex digits.
- **Target resolution order** (stops at the first kind of match):
  1. Full ID (`kind:uuid`).
  2. Case-insensitive label.
  3. 1-based position (tab order for windows).
  4. ID suffix (≥4 hex characters).
- **Ambiguity:** if a target matches more than one resource, the command mutates nothing, prints the candidates, and exits with status `3`. Passing a full `block:<uuid>` where a session is expected resolves to the session containing that block (`-s "$REX_BLOCK"`).

## Feature pillars

- **Session restore:** client restarts keep everything live on the server; server restarts restore sessions, tabs, panes, labels, cwds, and trusted programs via the Program Resume Protocol (OSC 7577) or process detection rules.
- **Program Status Protocol (OSC 7501):** programs report `idle`, `working`, `done`, `blocked` (`permission`/`question`/`auth`), or `error`, with optional `progress` (0–100) and hierarchical IDs; Rex surfaces status in tabs, the session picker, notifications, and Lua events.
- **Scripting and API:** a self-describing JSON-Schema control API (`rex api list|describe|call`, `/api/help`, `/llms.txt`), a uniform CLI with `--json`/`-q`/`--short`, and Lua 5.1 scripting (`init.lua` on the server, `rex do` scripts on the CLI).
- **Agent skill:** `rex skill setup` installs a thin skill stub (delegating to `rex skill show` so it never goes stale) plus `SessionStart` hooks for Claude Code and Codex.
- **Lua configuration:** keybindings, multi-key sequences (`ctrl+b>c`), stacked key modes (`mode/key`), custom typed actions (callable from command palette, keys, and CLI), custom palette UI (`rex.ui.input`/`pick`), and resume trust rules.
- **Remote hosts and local-feel tooling:** multi-host sidebar, `rex forward` (`-L`/`-R`, `open`, `share`, `ssh-agent`), `rex cp` (atomic scp-style transfer via an fs block), and `rex open` / `BROWSER=rex-open` (client-side URL/file opening with automatic localhost/OAuth port forwarding).

## Index

- [server-api.md](server-api.md) — transport, handshake, data model, complete method catalog, events, terminal I/O, and data plane.
- [cli-and-agents.md](cli-and-agents.md) — CLI targeting, exit codes, complete command catalog, shell scripting, agent skill, and community MCP.
- [lua-and-config.md](lua-and-config.md) — Lua runtime, availability matrix, `rex.*` API surface, events, keymaps, modes, and custom UI.
- [protocols.md](protocols.md) — OSC 7501 Program Status, OSC 7577 Program Resume, resume trust rules, session restore, and block plugins (unpublished).
- [clients.md](clients.md) — Mac app actions and settings, iOS differences, Windows status, and a prioritized feature list for a Rust replica.
- [server-and-security.md](server-and-security.md) — server modes (personal/shared/login), init integration, upgrades, remote access, device policy, crypto, and security gaps.
- [nd7-direction.md](nd7-direction.md) — draft direction for rebuilding nd7 as a security-hardened Rust replica of Rex, open design decisions, and a discussion milestone ladder.
- [first-five.md](first-five.md) — specification of the first five features to build (ADR-0008).
- [libnd7term.md](libnd7term.md) — nd7-render design; libnd7term itself moved to its own repository (ADR-0010).

## Glossary

| Term | Meaning in Rex |
| --- | --- |
| **Session** | Top-level workspace on a server holding windows, blocks, and a monotonic layout `revision`. |
| **Window** | A tab inside a session; contains one `tiled` layer and zero or more floating layers. (Client actions call this a "tab".) |
| **Layer** | Either the window's single `tiled` split tree or one floating overlay with normalized bounds and z-order. |
| **Block** | One application pane inside a window (or detached). Today user-facing blocks are terminals (`com.superlogical.terminal`). (Client actions call this a "pane".) |
| **Block creator / flavor** | Reverse-DNS provider name (e.g. `com.superlogical.terminal`) and variant (e.g. `com.superlogical.terminal.shell`). |
| **Client** | Any program connected to a server (Mac/iOS/Windows app, `rex` CLI, or a `rex do` script). |
| **Principal** | Transport-derived caller identity (`peer`, `windows_peer`, `tailscale`, or `anonymous`). |
| **Owner (of a block)** | The client whose preferences (such as viewport size) win for that block; gives no authorization rights. |
| **Data plane** | Separate WebSocket stream (`/api/data`, e.g. `rex.data.terminal.v1`) authorized by a one-time ticket from `data.connect`. |
| **OSC 7501** | Program Status Protocol: unauthenticated escape sequence for reporting program state and progress. |
| **OSC 7577** | Program Resume Protocol: token-authenticated (`OSC7577_TOKEN`) escape sequence for reporting a restart command. |
| **Device policy** | Admin-locked JSONC / MDM / Registry file controlling remote access features, failing closed if tampered with. |
