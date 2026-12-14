# Rex Server API

Source: Rex docs (`https://www.superlogical.com/rex/docs/reference/api`, `https://www.superlogical.com/rex/docs/automate/server-api`) as read on 2026-12-12 (Rex server build 2275 installed locally); facts may have changed.

Note on `[Snapshot]`: in the Rex API docs, `[Snapshot]` marks a method available on the snapshot release channel (pre-preview), not a state snapshot. State snapshots are returned separately via `session.view` and `session.attach`.

## Transport, handshake, and versioning

### Listeners

By default, a Rex server listens only locally: a Unix socket on macOS/Linux/FreeBSD, or an owner-only named pipe on Windows (`\\.\pipe\rex-<SID>`). Additional listeners are added via `--extra-listen`:

- `tailnet-serve:///run/rex/serve.sock` — behind Tailscale Serve, which forwards caller identity.
- `tailnet://:7297` — plain HTTP on the tailnet address; Tailscale identifies the caller.
- `http://10.0.0.5:7297` or `:7297` — plain HTTP; refused unless `--allow-anonymous` is set.
- Built-in Tailscale (`--tailscale`) — HTTPS at `https://rex.<tailnet>.ts.net`.
- SSH (`ssh://[USER@]HOST[:PORT][/SOCKET]`) — client invokes the system `ssh` binary to reach the remote Unix socket (auto-starting the user's personal server unless `REX_AUTOSTART=0`).
- Bare host resolution order: HTTPS `:443`, then HTTPS `:7297`, then HTTP `:7297`.

### Framing and encoding

- Control API methods take one JSON object and return one JSON object, validated strictly against JSON Schemas (`additionalProperties: false`, so misspelled fields fail).
- Errors include an HTTP-like `status` and a machine-readable `code`, e.g. `status=400 code=bad_request`, or HTTP `403` for local-only methods called remotely.
- Over HTTP, the server also serves `GET /api/help` (the `help.all` JSON plus an `http` field) and `/llms.txt` (Markdown version).
- The control channel is HTTP/WebSocket on every transport, Unix socket included, with replies and events multiplexed on one long-lived connection (inferred — the docs do not publish the exact wire envelope or request-id field).

### Handshake and versioning

- On connect, the client sends a `hello` message whose `client` object has `label`, `name`, `version`, and `kind` (e.g. `app`, `other`). The server sanitizes rather than rejects: `label` > 64 bytes is truncated (invalid labels dropped), and `name`/`version` are cut at 256 bytes.
- Recommended first call: `session.bootstrap`.
- `server.version` returns `rex_version`, `platform`, `api_revision`, and `api_min_revision` (missing means `0`).
- Clients must ignore unknown fields, unknown event types, unknown `placement` values, and unknown `reason` values for forward compatibility.

## Self-describing API

The server documents its own API at runtime so CLI and Lua clients stay matched to the server's version:

- `help.all` (CLI: `rex api list [--json]`, `rex api describe <method> [--json]`, `rex api call [-s <session>] <method> [json|@file|-]`).
- Each method entry provides `name`, `description`, `input_schema`, `output_schema`, and (where present) `request_example`, `response_example`, and `validation_notes`.
- Calling an unavailable method returns `method_not_found`.

## Error codes

`bad_request`, `session_not_found`, `not_found`, `conflict`, `method_not_found`, `not_supported`, `refused`, `client_unavailable`, `timeout`, `too_large`, `internal`, plus HTTP `403` when a local-only method is called over a non-local transport.

## Data model

- **IDs:** typed prefix + UUIDv7 (`session:<uuid>`, `window:<uuid>`, `block:<uuid>`, `split:<uuid>`, `layer:<uuid>`, `client:<uuid>`). Immutable and never reused. Short IDs are the trailing 6 hex digits; resolution accepts 4–32 trailing hex digits. A full `block:<uuid>` can stand in for its session.
- **Server:** `host_id` (shared across servers that share files), `instance_id` (per process), `config {generation, hash}`, `tailscale`, `pairing` (local callers only), and a host list.
- **Host:** `id` (client-chosen), `label` (`≤64` chars, case-insensitively unique), `endpoints[]` (no unix or named-pipe paths), `updated_at`, `source` (e.g. `init.lua:4` when declared in config). Unknown fields are preserved.
- **Session:** `session_id`, `label` (`≤128` chars; auto-generated like `quiet-meadow`), global order position, `windows`, active window, and monotonic `revision` (starts at `0`, +1 on every view change).
- **Window (tab):** `window_id`, `label` (default `Window <short>`), 1-based tab position, one `tiled` layer (keeps its `layer_id` even when empty), z-ordered stack of floating layers, per-window focused block, and two zoom fields (`tiled_zoomed_block_id`, `zoomed_block_id`).
- **Layer:** `layer_id`, kind (`tiled` or floating). Floating layers carry `bounds: [x, y, w, h]` as fractions of the window, z-order, and `state` (`normal` omitted, or `minimized`).
- **Split:** `split_id`, `direction` (`horizontal` = `before` is left; `vertical` = `before` is top), `before`, `after`, `ratio` (`0..1`, default `0.5`).
- **Layout node:** either `{block: {flavor, options?, label?}}` or `{split: {direction, before, after, ratio?}}`. Layout creation is atomic (all-or-nothing).
- **Block:** `block_id`, `label` (`≤128` chars), `creator_name` (e.g. `com.superlogical.terminal`), `flavor` (e.g. `com.superlogical.terminal.shell`), `placement` (placed or `detached`), `window_id`/`layer_id` when placed, `owner` (a `client_id`), and named data sources (`data_ref_id`, e.g. `terminal`). Ownership resolves conflicting client preferences such as terminal size and grants no authorization rights.
- **Block creator:** `name`, `flavors` (each with `options_schema`), `api.methods` (`args_schema`/`output_schema`), and `actions`.
- **Client:** `client_id`, `label` (`≤64` bytes, no control chars, non-unique, never used for authz), `info {kind, name, platform, version}`, `principal`, `connected_at`, `connection_state` (`lost` kept 60 s for reconnect), declared `actions`, loaded Lua scripts, keymap, undo-close history, and per-principal focus history.

## Method catalog

Methods marked `†` are accepted over the local Unix socket or named pipe only; remote callers receive HTTP `403`. Most `session.*` methods require `session_id` and that the caller is attached to that session (otherwise `conflict`).

### `block`
- `block.close` — close a block (`session_id` + exactly one of `block_id`/`window_id`; optional `keep_last`, `undoable_for_secs` ≤ 600).
- `block.event` — inject a raw input event (`session_id`, `block_id`, `event: {type, payload}`). Clients may send only `key`, `paste` (`{text}`), `mouse`, `wheel`, and `focus` (`{action: "in"|"out"}`). Bypasses Lua keybindings.
- `block.method` — invoke a block method by short name (`session_id`, `block_id`, `method`, `args`). Also callable directly by full name (`com.superlogical.terminal.write` with `{session_id, block_id, args}`). Creator mismatch returns `conflict`.

### `block_creator`
- `block_creator.list` — list creators sorted by name, with flavors, `options_schema`, `api.methods`, and `actions`.

### `client`
- `client.action` — run a config action or block action/method (`action`, `args`, `origin`: `key|palette|api` — `script` rejected, `session_id`, `block_id`, plus `servers[]`/`server` for cross-server Lua). 30 s limit; cross-server calls return via `client_call_requested`.
- `client.inspect` — inspect a client and its declared actions by `client_id`.
- `client.key` — deliver a key giving Lua bindings first chance (`session_id`, `key`, `block_id?`, `prefix[]` for sequences — server holds no state between keys). Returns `{handled}`. 5 s Lua handler limit.
- `client.keymap` — merge keymap layers (`defaults` → config file → client scripts → `overrides`). Returns bindings, `modes`, `actions`, diagnostics, `config {instance_id, hash, generation}`.
- `client.list` — list connected clients in connection order; filters `session_id`, `kinds`.
- `client.perform` — ask another client to perform one of its declared actions (`client_id`, `action` ≤ 256 B, `args`, `origin`, `session_id`, `block_id`, `timeout_ms` default 10 s / max 30 s). Queue cap 16 per client (`client_unavailable`). Server stamps the real caller.
- `client.reply` — answer `client_call_requested`, `client_perform_requested`, or `client_prompt_requested` (`call_id`, `result` or `error` truncated at 4096 B). Prompt results: `{text}`, `{ids}`, or `{cancelled: true}`.
- `client.set_label` — set the calling client's own label.
- `client.set_script` — replace this client's Lua scripts (`scripts[]`, 5 s load limit); returns diagnostics.
- `client.undo_close` — reopen the caller's most recent undoable close (block, window, or session) with the same IDs. No redo.

### `data`
- `data.connect` — `{session_id, block_id, data_ref_id, subprotocol?}` → one-time ticket + `expires_in_ms`. Requires a real attach (`session.attach` or `session.bootstrap`).

### `focus_history`
- `focus_history.reverse` — step back through the calling principal's focus changes (`session_id`, `not_session_id`, `window_id`, `not_window_id`, `cursor`).

### `help`
- `help.all` — return `methods` and `block_types` with JSON Schemas.

### `hosts`
- `hosts.list` — list saved hosts and diagnostics.
- `hosts.put` — idempotent upsert of a `host` by `id`; emits `hosts_changed`. File limit 1 MiB (`too_large`).
- `hosts.remove` — idempotent remove by `id`; returns `{removed}`.

### `server`
- `server.apple.grant_file_access`† — macOS sandbox file-access handoff (`files[]` ≤ 256 with `path`/`token`); returns per-file `readable` or `denied`.
- `server.apple.privacy_status`† — macOS TCC permissions and `responsible_path`.
- `server.config_reload`† — reload `init.lua`; emits `keymap_changed` (and `hosts_changed`). Returns diagnostics without failing on Lua errors.
- `server.pairing.open`† (`name?`), `server.pairing.confirm`† (`device_id`), `server.pairing.reject`†, `server.pairing.remove`†, `server.pairing.close`† — device pairing lifecycle (`nodekey:` + 64-hex device ID, 5-minute window, matching code confirmation).
- `server.status` — server identity, session count, config, tailscale, and pairing (pairing omitted for remote callers).
- `server.stop`† — stop the server (`if_idle?` is atomic check-and-stop).
- `server.tailscale.enable`† (`allow_tailnet_members` required; `hostname`, `auth_key`, `advertise_tags`, `control_url`, `outbound`), `server.tailscale.disable`†, `server.tailscale.login`†, `server.tailscale.logout`†, `server.tailscale.rename`† (`hostname`).
- `server.version` — build version, platform, `api_revision`, `api_min_revision`.
- `server.whoami` — caller's `principal` and server account.

### `session`
- `session.attach` — attach to a session; returns `view`, `seq`, `client_id` and starts delivering its events. Idempotent.
- `session.attach_all` — subscribe to server-wide events (`event_scope`: `session` or `all`) plus session list; does not attach to any single session.
- `session.bootstrap` — combined `attach_all` + `attach` + optional `data_tickets` (≤8 kinds) in one round trip.
- `session.close_layer` — close a floating layer and its blocks (`layer_id`).
- `session.close_window` — close a window (`window_id?`, `undoable_for_secs?`).
- `session.create` — atomically create a session (`label?`, `initial_windows[]`, `idempotency_key?`). Does not attach the caller; blocks start unowned.
- `session.describe_block` — block details plus its API (methods, events, actions).
- `session.destroy` — destroy a session (`undoable_for_secs?` hides it until expiry).
- `session.detach` — leave a session; owned blocks pass to the next client in line.
- `session.detach_block` — remove a block from its window while keeping it running.
- `session.disown_block` — release ownership of `block_ids?`; returns new owners.
- `session.float_block` — move `block_id` into a new floating layer with `bounds`.
- `session.focus_block`, `session.focus_direction` (`direction`, `wrap`; ties broken by per-user focus history), `session.focus_next_pane`, `session.focus_previous_pane`, `session.focus_next_window`, `session.focus_previous_window` (all take `wrap`), `session.focus_window`.
- `session.help` — `help.all` scoped to one session.
- `session.list` — list sessions in global order.
- `session.list_blocks` — list all blocks (including detached) sorted by ID, with `placement`, `window_id`, `layer_id`.
- `session.list_clients` — clients attached to the session (excludes `attach_all`-only connections).
- `session.lower_layer` / `session.raise_layer` — reorder floating layer z-order (`layer_id`, `relative_layer_id?`).
- `session.move` — reorder sessions (`before_session_id?`); emits `session_moved`.
- `session.move_block` — move `block_id` relative to `anchor_block_id` (`direction?`, `side?`, `ratio?`), including across windows and layers.
- `session.move_window` — reorder windows (`window_id`, `before_window_id?`).
- `session.new_block` — create a detached block (`flavor`, `options?`, `label?`, `idempotency_key?`).
- `session.new_layer` — create a floating layer (`window_id?`, `bounds`, `layout`, `focus?`, `idempotency_key?`).
- `session.new_split` — split around `anchor_id?` (block or split) or `window_id?` (`direction`, `side`, `ratio?`, `layout`, `focus?`, `idempotency_key?`).
- `session.new_window` — create a window (`window_label?`, `layout`, `focus?` default `true`, `idempotency_key?`); returns `block_ids`.
- `session.own_block` — claim ownership (`block_ids?`, `mode`: `take|request`). Maintains an ownership queue; a dropped owner reclaims its blocks on reconnect within the 60 s grace window.
- `session.resize_layer` — resize/reposition a floating layer (`layer_id`, `bounds`).
- `session.resize_pane` — adjust split ratio (`direction`, `before_block_id`, `after_block_id`, `ratio`); always bumps `revision`.
- `session.set_block_label`, `session.set_label`, `session.set_window_label` — update labels; return `{revision}`.
- `session.set_layer_state` — set floating layer `state` (`normal|minimized`, `focus?`).
- `session.swap_blocks` — swap `block_id` and `other_block_id`.
- `session.transfer_window` — move `window_id` to `to_session_id` (`before_window_id?`, `focus?`). Preserves IDs; ends active data streams; `REX_SESSION` inside already-running programs goes stale.
- `session.view` — structural snapshot (windows, layouts, layers, owners, zooms, `revision`); no block content.
- `session.zoom_block` — zoom/unzoom (`block_id?` or `window_id?`, `zoom?` toggles if omitted).

### `target`
- `target.complete` — return completions (`kinds`, `prefix`, `context?`, `scope?`) grouped by labels, positions, then short IDs.
- `target.resolve` — resolve `queries[]` (`kinds`, `context {block_id, session_id, client_id}`, `scope {session, window}`). Returns per-query `status` (`ok`, `not_found`, `ambiguous`) and `candidates` (`kind`, `where`).

### Block methods (`com.superlogical.terminal`)

Discovered via `help.all` / `rex block inspect`. Known terminal methods across the docs:

- Screen & state: `format` (returns `content` in text/HTML/VT; options `trim`, `unwrap`, `area`), `process`, `pwd`, `title`, `size`, `modes`, `input_mode`.
- Input & control: `write`, `input` (`{parts: [{paste}, {key}, ...]}`), `reset`, `clear`, `resize`, `set_theme`.
- Programs & system: `program_status`, `program_resume_records`, `list_dir`, `ports`.
- Data transfer: `clipboard_read`, `blob_read`, `upload_begin`, `download_begin`.

## Events and subscriptions

### Scopes and delivery

- `session.attach(id)` — all events for that session, including `block_event`.
- `session.attach_all{event_scope: "session"}` — every session's structural events (no `block_event`) plus `session_created`, `session_destroyed`, `session_moved`, `tailscale_status_changed`.
- `event_scope: "all"` — adds `block_event` plus `client_joined`, `client_left`, `client_changed`, `client_performed`, `client_script_events_dropped`.
- Broadcast regardless of scope: `keymap_changed`, `hosts_changed`.
- Directed to one client only: `client_call_requested`, `client_perform_requested`, `client_prompt_requested`, `client_prompt_ended`.

### Consistency and backpressure

- Every event carries a gapless, ordered `seq`. The snapshot response (`session.attach` / `session.bootstrap`) also carries `seq`; clients apply the snapshot and then events with strictly higher `seq`.
- **Backpressure:** if a client falls more than **8 MiB** behind, the server closes the connection rather than skipping events; the client reconnects and re-bootstraps.
- `session_view_changed {revision}` is a thin invalidation carrying no payload and may arrive out of revision order; clients refetch `session.view` only when `revision` is greater than what they hold.

### Wire envelope and event list

On the wire (and in `rex events --json`), events are `{type, payload}`. Session events wrap as `{type: "session_event", payload: {session_id, event: {type, payload}}}` and block events wrap again as `{type: "block_event", payload: {block_id, creator_name, name, payload}}`.

- **Session events:** `window_created`, `window_closed`, `window_label_changed`, `active_window_changed`, `block_created`, `block_closed` (`reason: request|exit|session`), `block_owner_changed` (`reason: create|take|request|disown|lost|disconnect|restore`), `session_label_changed`, `session_view_changed`, `client_connected`, `client_disconnected`, `client_connection_changed`, `creator_changed`.
- **Terminal events:** `child_exited`, `pwd_changed` (`file://` URL), `title_changed`, `bell`, `process_changed`, `ports_changed`, `size_changed`, `selection_copied` (omits `text` when large; fetch via `blob_read`), `url_clicked`, `desktop_notification`, `progress_report`, `clipboard_written`, `program_status_changed`, `program_status_removed`, `program_resume_changed` (commands omitted so secrets are not broadcast).
- **Server events:** `session_created`, `session_destroyed`, `session_moved`, `client_joined`, `client_left`, `client_changed`, `client_performed`, `client_script_events_dropped`, `keymap_changed`, `hosts_changed`, `tailscale_status_changed`.

## Terminal I/O and data plane

- **Input paths:**
  1. `block.event` — raw `key`/`paste`/`mouse`/`wheel`/`focus`, bypassing Lua keybindings.
  2. `client.key` — Lua keybindings get first chance.
  3. `com.superlogical.terminal.input` — atomic sequence of `{parts: [{paste: "..."}, {key: "enter"}]}`. With bracketed paste enabled, newlines in `paste` stay literal; otherwise they become CR.
- **Ordering:** on one connection, `client.key`, `client.action`, `block.event`, and layout/focus-changing methods run serially in arrival order. `block.method` is not ordered with them. `block.close` waits for earlier focus-changing calls. `client.reply` bypasses the queue.
- **One-shot screen read:** `com.superlogical.terminal.format`.
- **Streaming data plane:**
  1. Call `data.connect` → receive a one-time ticket + `expires_in_ms`.
  2. Open a WebSocket to `/api/data` and send the ticket in a `HELLO` message with a subprotocol such as `rex.data.terminal.v1`.
  3. Server may reply `REJECT` with a numeric reason (`0x01` unknown ticket or wrong user, `0x07` wrong subprotocol) or close with WS `1008` if unsupported. Tickets are burned even on failure and bound to the issuing user.
  4. Data framing is binary and likely carries a VT/libghostty state stream (inferred).
- **Resize:** there is no standalone resize RPC on the session; terminal dimensions follow the block `owner` client (clients report viewport size over the data connection — inferred), and `size_changed` reports which client's size was applied.

## Security notes

- **No per-method or per-block authorization:** `server.whoami` reports `principal.kind` (`peer`, `windows_peer`, `tailscale`, `anonymous`), fixed for the connection lifetime, but any connected client can invoke any non-local-only method on any session or block.
- **Transport gate for admin methods:** `†`-marked server methods (pairing, tailscale, `config_reload`, `stop`, `apple.*`) return `403` over non-local transports.
- **Data-plane tickets:** one-time, short-lived, user-bound, optional subprotocol binding, issued only to attached clients.
- **Spoofing guards:** `client.perform` stamps the real caller; `origin: "script"` is rejected from external API calls (`rex.invoke` only); `idempotency_key` (≤128 B) is scoped per method per principal.
- **Cross-server Lua isolation:** cross-server calls round-trip through the client (`client_call_requested`), so a server never holds credentials for other servers.
- **Secrets:** Tailscale `auth_key` is never logged, saved, or returned; resume commands are stripped from broadcast events.
- **No documented rate limits** beyond hard caps (`undoable_for_secs` ≤ 600, `client.perform` queue 16, `data_tickets` ≤ 8, `grant_file_access` ≤ 256, hosts file ≤ 1 MiB, event backlog ≤ 8 MiB, Lua timeouts 5 s / 30 s).
