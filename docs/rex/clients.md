# Rex Clients: Feature Inventory

Source: Rex docs (`https://www.superlogical.com/rex/docs/reference/mac-actions`, `mac-settings`, `ios-actions`, `ios-settings`, `installation`, `windows/installation`, `windows/running`) as read on 2026-12-12 (Rex server build 2275 installed locally); facts may have changed.

Items marked `[BE]` are tagged "Bleeding Edge" (snapshot channel only) in the Rex docs. Note on naming: client actions refer to server **windows** as "tabs" (`client.tab.*`) and server **blocks** as "panes" (`pane.*`). Neither the Mac nor iOS reference lists dedicated "clipboard sync" or "file drop" actions; the closest equivalents (OSC 52 policy and `pane.insert_file`/`insert_photo`) are noted below.

## Mac app: actions by feature area

- **Workspace windows:** `client.window.new` (⇧⌘N), `client.window.close` (⇧⌘W), `client.window.fullscreen.toggle` (⌃⌘F), `client.close` (⌘W: pane → tab → window).
- **App / meta:** `client.palette.toggle` (⇧⌘P), `client.settings` (⌘,), `client.diagnostics` (⇧⌘,), `client.onboarding` (migrating from ghostty/tmux/zellij), `client.permissions` (macOS TCC: Full Disk Access, Screen Recording, System Audio), `client.version.copy`, `client.debug.copy`, `client.notice.dismiss` (⇧⌘.), `client.shortcuts.edit`, `client.agents.setup`, `client.server.restart`, `client.url.open {url}`.
- **Updates:** `client.update.accept` (⇧⌘U), `client.update.accept_when_idle` (⌥⇧⌘U), `client.update.check`, `client.update.status`, `client.update.install`, `client.update.set_automation`, `client.update.set_channel`.
- **Global summon & quick terminal:** `client.visibility.toggle`, `client.quick_terminal.toggle` (Quake-style dropdown over any app).
- **Device pairing:** `client.pair_device` (QR code over Tailscale for iOS/iPadOS).
- **Sessions:** `session.new` (⌘N), `session.new.on_host` (⌥⌘N), `session.switch` (⌘K picker), `session.select`, `session.next`, `session.previous`, `session.rename`, `session.close`, `session.undo_close` (⇧⌘T; server keeps closed panes recoverable for a grace window — inferred), `session.refresh` (⌘R), `session.collapse`, `session.expand`, `session.collapse_others`.
- **Hosts:** `client.host.switch`, `client.host.add`, `client.host.remove`, `client.host.disconnect`, `client.host.connect`.
- **Port forwarding:** `client.host.forward_port`, `client.host.close_port_forward` `[BE]`.
- **Tabs (windows):** `client.tab.new` (⌘T), `client.tab.close` (⌥⌘W), `client.tab.close_others`, `client.tab.rename`, `client.tab.next` (⌃Tab, ⇧⌘]), `client.tab.previous` (⌃⇧Tab, ⇧⌘[), `client.tab.goto {index}` (⌘1–9, -1 = last), `client.tab.move`, `client.tab.move.backward` (⌃⇧↑), `client.tab.move.forward` (⌃⇧↓), `client.tab.move_to_new_window`, `client.tab.move_to_previous_session`, `client.tab.move_to_next_session`, `client.tab.mute`, `client.tab.unread` (⌥⌘U).
- **Splits / layout:** `pane.split {right|down|left|up|auto}`, `pane.split.left/right/up/down/auto` (⌘D, ⇧⌘D, ⌘↩), `pane.move` and `pane.move.left/right/up/down` (⌥⇧⌘arrows), `pane.balance`, `pane.resize {direction, amount=5}`, `pane.zoom` (⇧⌘↩), `pane.close` (⌘W), `pane.close_others`, `pane.move_to_new_tab`, `pane.move_to_tab`, `pane.rename`, `pane.copy_id`.
- **Floating panes:** `pane.float` (⌥⌘↩), `pane.new_floating` (scratchpad), `pane.minimize_floating` (⌥⌘M), `pane.minimize_all_floating` (⌥⇧⌘↩; minimized panes dock as corner capsules).
- **Navigation:** `pane.focus` + `.left/right/up/down` (⌥⌘arrows), `pane.focus_next` (⌘]), `pane.focus_previous` (⌘[), `client.navigate.back` (⌥⌘[) / `.forward` (⌥⌘]), `pane.go_to` "Go to Anything…" (⌘P), `pane.go_to_directory` (⇧⌘G), `pane.view_activity`.
- **Shell integration & scrolling:** `client.prompt.previous` (⌘↑), `client.prompt.next` (⌘↓), `client.scroll.page_up/page_down/lines/pages/top/bottom`.
- **Copy / paste / copy mode:** `pane.paste`, `pane.copy`, `pane.select_all`; full vim/tmux-style copy mode: `pane.copy_mode.enter` (⇧⌘C), `.exit`, `.move` (word/line/screen/page/history/paragraph motions + shift-arrow mark mode), `.select {char|line|block}`, `.swap_ends`, `.yank`, `.copy_to_line_end`, `.search`, `.search_again`, `.find`, `.find_again`, `.count`.
- **Find:** `client.find.open` (⌘F), `client.find.next` (⌘G), `client.find.previous` (⇧⌘G).
- **File / path insertion:** `pane.insert_path` (⌃⌘I, integrated path browser), `pane.insert_photo`, `pane.insert_file` (uploads local file to the session host and types its path — inferred), `client.quick_look` (⌘Y).
- **Keys / modal input:** `pane.send_key`, `client.key.forward`, `client.mode.enter/exit/exit_all`, `client.key_hints.show` (which-key popup), `client.list.next/previous` `[BE]`.
- **Chrome & themes:** `client.font.increase/decrease/reset`, `client.sidebar.toggle` (⌘/), `client.sidebar.activity.toggle` (⌘.) + `.by_session`/`.by_priority`, `client.sidebar.filter.focus` (⌥⌘F), `client.tab_style.toggle` (⇧⌘S), `client.toolbar.reveal`, `client.pane_header.reveal`, `client.theme.change`, `client.theme.import` (Ghostty/iTerm), `client.appearance.switch_mode`, `client.config.copy_path`, `client.config.reload`.
- **Settings-as-actions:** ~85 `client.setting.*` actions mirror settings so scripts can toggle or adjust them, including per-status notification actions (`status_working`, `status_blocked`, `status_error`, `status_done`).

## Mac settings (grouped)

- **Integrations:** agent setup (Claude Code, Codex, OpenCode, Pi) and "Let agents name sessions".
- **Notifications:** in-app position; program activity in tabs (OSC 7501 working dots, progress pies, animated blocked tabs), idle inclusion, system notifications, Dock badge, sounds & volume, per-status notification matrix; OSC 9/777 terminal notifications; Tailscale notices.
- **Server & Tailscale:** bundled/downloaded server status, API compatibility skew, QR pairing, embedded Tailscale serving (hostname, owner-only vs. tailnet members, tags, Headscale control server).
- **Interface:** light/dark/auto, Glass/Classic, tint, transparency/blur/saturation/brightness, specular highlights; toolbar layout (above/below/left/right) and auto-hide; tab icons; closing-last-tab policy; pane padding, program-color fill, active highlight animation, inactive dim, autobalance, focus-follows-mouse, floating capsule anchor; Undo Close time limit; trackpad pinch-zoom / sidebar swipe; Quick Terminal (hotkey, host, display, pin edge, size, **hide during screen sharing**).
- **General:** update channel/automation, client `Label`, **Remote Control** (security gate allowing `rex do` / other clients to drive the GUI), Dock/menu-bar icon, open at login.
- **Themes, typography, colors, cursor, keyboard:** built-in + custom theme editor, Ghostty/iTerm import, variable fonts, ligatures, fallback fonts, Display P3, contrast, cursor style/blink/thickness/rounded/smooth/shaders `[BE]`, Option-as-Alt variants, smooth scrolling, **smooth terminal resizing** (client holds a replicated grid and reflows locally without waiting for the server), copy-on-select.
- **Terminal › Permissions (security-relevant):**
  - **Clipboard read access** `[BE]` — `ask | allow | deny` for OSC 52 clipboard reads (clipboard "sync" across hosts is OSC 52 relayed from remote programs to local clipboard — inferred).
  - **Links that open apps** `[BE]` — `ask | always | never` for custom schemes (`ssh://`, `vscode://`, OSC 8 hyperlinks).
  - **Trusted links** `[BE]` — allowlist of always-open schemes/links.
- **Remote Hosts:** host list, SSH prompt handling, SSH agent picker (system, Secretive, 1Password, Bitwarden, yubikey-agent, gpg-agent, custom) and key count.
- **Developer:** Developer Mode, local API URL, **Web Client Origins** (`Allowed origins` / `Origin pattern` for WebSocket streams — suggests a web client exists or is planned — inferred), "Connect through this server's Tailscale".

## iOS differences

- **Client-only** (no local bundled server); connects over SSH (built-in `swift-nio-ssh`, classical KEX only, Secure Enclave keys) or embedded userspace Tailscale (with DERP diagnostics and VPN coexistence).
- **iOS-only actions:** `client.keyboard.show`, `client.keyboard.hide`, `client.composer.open` ("Compose Input…" — native prompt composer with image/file attachments aimed at AI agents).
- **Key Bar & Joystick:** customizable keyboard accessory bar (arrows, Esc, Tab, Ctrl/Opt/Shift, shortcut groups including slash commands, punctuation bar, symbols, haptics) and an arrow joystick with configurable repeat intervals.
- **Subset of Mac actions:** keeps splits, floating panes, zoom, move-pane, themes (including bundled monospace fonts), and `insert_photo`/`insert_file`; omits copy mode, Find, Quick Look, Quick Terminal, key modes, tab mute/unread, and update actions. Debug view exposes a multi-server "Hub" (client-side sync multiplexer — inferred).

## Windows status

- **Client:** alpha only (available via Discord enrollment). Linux GUI client is not yet available.
- **Server:** GA, personal server only (no shared/login server, no socket activation, no `tailnet-serve://`, no `rex terminfo setup`). Single `rex.exe` + bundled `OpenConsole.exe` (ConPTY). Listens on `\\.\pipe\rex-<SID>`. Runs with a **reduced (non-elevated) token** even for admins unless explicitly launched elevated via `rex server run`, and passes an **allowlisted environment** to terminals. Shells: `pwsh` → `powershell` → `%ComSpec%`.

## Feature prioritization for a Rust replica (our judgement)

### Core v1 (must have)
1. Client/server split: persistent server owning PTYs, sessions → windows (tabs) → blocks (panes) with immutable IDs, versioned API, local socket/pipe, layout persistence across restarts.
2. Session operations: new, switch picker, next/prev, rename, close, undo-close with grace period, closing-last-tab policy.
3. Tabs and splits: new/close/rename/reorder/goto 1–9; split L/R/U/D/auto, directional/next/prev focus, move/swap, resize, balance, zoom, move pane to tab.
4. Terminal renderer: GPU grid with scrollback, local reflow on resize, fonts/fallbacks, light/dark themes + Ghostty/iTerm import, cursor style/blink.
5. Copy/paste, select all, Find, and vim-style copy mode (motions, search, char/line/block select).
6. Unified action registry + command palette + Lua `init.lua` (`bind`, modes, sequences, config reload).
7. Shell integration: prompt marks (OSC 133), generated titles, cwd tracking (OSC 7 — inferred).
8. Remote hosts over `ssh://` (SSH agent selection, host-key prompts).
9. Security gates: OSC 52 clipboard-read prompt/policy, custom-scheme link policy, opt-in Remote Control for GUI actions, WebSocket origin allowlist, non-elevated server token, env allowlist.
10. Full core CLI (`ls`, `new`, `run`, `split`, `send`, `capture`, `wait`, `events`, `do`, `server`).

### Nice to have (v1.x)
- Program activity UI (OSC 7501 status, tab indicators, activity sidebar, notifications, dock badge, sounds, mute/unread; OSC 9/777).
- Agent integration (`skill setup`, hooks, session naming).
- Go to Anything, Go to Directory, navigate back/forward history.
- Floating panes + minimized capsules; Quick Terminal (global hotkey, hide during screen sharing).
- Port forwarding (`forward`), file/photo upload insertion (`insert_path`/`insert_file`/`insert_photo`).
- Tailscale integration, QR pairing, multi-host hub, client labels, update channels.

### Platform-specific polish
- **macOS:** Glass/Classic vibrancy, specular highlights, Display P3, cursor shaders, trackpad pinch/swipe, Quick Look, Dock/menu-bar modes, TCC helper, Option-as-Alt modes.
- **iOS:** Key Bar, joystick, native Compose Input, Secure Enclave SSH keys, embedded Tailscale.
- **Windows:** ConPTY bundling, Windows Service / Run-key install, Event Log, WinGet/MSI packaging.
